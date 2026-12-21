import { HttpError } from "./auth.ts"
import { invalid, Obj, object } from "./wire.ts"

// Native Anthropic Messages translation. Clients stay on OpenAI Chat Completions.
// Thinking text streams to clients as reasoning deltas. A reply with signed thinking also carries
// its whole content as one opaque `reasoning_details` entry; a client that hands it back unchanged
// on that assistant message gets the content replayed verbatim, so the next tool round reuses the
// model's reasoning instead of re-deriving it.

export const ANTHROPIC_VERSION = "2023-06-01"
// Models that always think: requesting a summarized display only makes the thinking visible (it is
// streamed as it arrives, so the client never sits through minutes of silence) and changes no cost.
// Unlisted models get no `thinking` field at all: on models where thinking is optional it would
// switch it on.
const ALWAYS_THINKS = new Set([
  "claude-opus-5-6",
  "claude-opus-5-5",
  "claude-opus-5",
  "claude-sonnet-5-6",
  "claude-sonnet-5-5",
  "claude-sonnet-5",
  "claude-haiku-5-5",
  "claude-fable-5-1",
  "claude-fable-5",
])
// The fast tier answers without thinking: first visible token ~0.7 s vs ~1.3 s adaptive, same
// accuracy on a 300-call warm-cache probe (2026-11-02). A json_schema request keeps adaptive.
const THINKING_OFF = new Set(["claude-haiku-5-5"])

const COMBINATORS: readonly string[] = ["anyOf", "oneOf", "allOf"]
const isObj = (v: unknown): v is Obj => !!v && typeof v === "object" && !Array.isArray(v)
const own = (o: Obj, k: string) => Object.hasOwn(o, k)
const hasCombinator = (o: Obj) => COMBINATORS.some((k) => own(o, k))
// Connector schemas are untrusted: assign as an own data property even for a key like "__proto__".
const put = (o: Obj, k: string, v: unknown) =>
  Object.defineProperty(o, k, { value: v, enumerable: true, writable: true, configurable: true })
const strings = (v: unknown) =>
  Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []
// Key-order-insensitive equality, so {type, format} and {format, type} are one definition. The
// recursion is bounded: wire.ts refuses a tool schema deeper than 32 levels (schema_too_large),
// and every value canonicalized here is a subtree of it.
const canonical = (v: unknown): string =>
  Array.isArray(v)
    ? `[${v.map(canonical).join(",")}]`
    : isObj(v)
    ? `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonical(v[k])}`).join(",")}}`
    : JSON.stringify(v) ?? "null"
const MAX_SHAPES = 8
const MAX_NOTE = 600
const MAX_REF_HOPS = 8
const MAX_NESTING = 4
// Variants resolved per tool: $ref fan-out could otherwise expand a request-sized schema
// (already capped at 8,192 nodes by wire.ts) exponentially.
const MAX_EXPANSIONS = 256
// Keywords a variant may carry that flattening keeps (properties, required) or that say nothing
// about validity; any other one in a variant (additionalProperties, if/then, not, ...) is dropped
// and logged as lossy.
const HARMLESS = new Set([
  "type",
  "properties",
  "required",
  "title",
  "description",
  "$schema",
  "$id",
  "$comment",
  "$defs",
  "definitions",
  "examples",
  "default",
])
// Warnings are per tool and reason, once per isolate, so a broken connector is named without a
// line on every turn.
const LOGGED = new Set<string>()
const MAX_LOGGED = 1_000

// Anthropic refuses a tool whose input_schema has anyOf/oneOf/allOf at the top level (400
// "input_schema does not support oneOf, allOf, or anyOf at the top level") and the refusal fails
// the WHOLE request, so one connector tool (MCP servers built on zod unions emit these) failed
// every turn. Such a schema is flattened to a single object: every variant's properties, with
// `required` = fields every alternative needs (allOf: any part needs). A property defined
// differently keeps every definition nested (allowed below the top level): an allOf of the parts'
// definitions, an anyOf of the alternatives', so a discriminated union is never narrowed to its
// first branch. Variants that are local $refs (siblings override the target, as in 2019-09+) or
// themselves combinators are resolved first; a $ref beside a top-level combinator applies like an
// allOf part. A schema without top-level combinators passes through untouched (same object, so
// prompt caching is unaffected); a missing or non-object schema becomes an empty object schema.
// Known trade: per-branch constraints are not enforced on the flat schema. A discriminated union
// accepts a mix of its branches (the hint names the required-field shapes, the connector still
// validates), and a branch's other keywords (additionalProperties: false, if/then, not, boolean
// variants) are dropped. Every such loss, and no properties recovered, an unresolved $ref, nesting
// or budget exhausted, logs a `tool_schema_flatten` warning with the tool name and a reason, never
// the schema. The added hint is capped at MAX_NOTE; the tool's own description is kept as given
// (wire.ts bounds the schema at 64 KB).
export function anthropicInputSchema(parameters: unknown, tool?: unknown): Obj {
  if (!isObj(parameters)) return { type: "object", properties: {} }
  let schema = parameters
  if (!hasCombinator(schema) && typeof schema.$ref === "string") {
    const target = resolveRef(schema, parameters)
    if (target === schema || !hasCombinator(target)) return parameters
    schema = target
  }
  if (!hasCombinator(schema)) return parameters
  const lossy = new Set<string>()
  const out = flattenSchema(schema, parameters, 0, { left: MAX_EXPANSIONS, lossy })
  if (!Object.keys(out.properties as Obj).length) lossy.add("no_properties")
  // Properties may be missing (none recovered, or a branch cut off by a limit or an unresolved
  // $ref): the flat object must not also forbid every property it failed to list.
  if (
    out.additionalProperties === false &&
    ["no_properties", "nesting", "budget", "unresolved_ref", "ref_hops"].some((r) => lossy.has(r))
  ) delete out.additionalProperties
  const name = typeof tool === "string" ? tool.slice(0, 128) : null
  for (const reason of lossy) {
    const key = `${name}\u0000${reason}`
    // Once the set is full, unseen keys are not logged either: no line on every turn.
    if (LOGGED.has(key) || LOGGED.size >= MAX_LOGGED) continue
    LOGGED.add(key)
    console.warn(JSON.stringify({ event: "tool_schema_flatten", tool: name, reason }))
  }
  return out
}

function resolveRef(v: Obj, root: Obj, lossy?: Set<string>): Obj {
  for (let hops = 0; typeof v.$ref === "string"; hops++) {
    if (hops === MAX_REF_HOPS) {
      lossy?.add("ref_hops")
      break
    }
    const m = /^#\/(definitions|\$defs)\/([^/]+)$/.exec(v.$ref)
    const defs = m ? root[m[1]] : undefined
    const target = m && isObj(defs) && own(defs, m[2]) ? defs[m[2]] : undefined
    if (!isObj(target)) {
      lossy?.add("unresolved_ref")
      break
    }
    const { $ref: _ref, ...rest } = v
    v = { ...target, ...rest }
  }
  return v
}

type Budget = { left: number; lossy: Set<string> }

function flattenSchema(schema: Obj, root: Obj, depth: number, budget: Budget): Obj {
  const out: Obj = {}
  for (const [k, v] of Object.entries(schema)) {
    if (!COMBINATORS.includes(k) && k !== "$ref") put(out, k, v)
  }
  // Per property: distinct definitions from the schema itself and its allOf parts (all apply),
  // then one group per anyOf/oneOf (one alternative applies).
  const defs = new Map<string, { all: unknown[]; any: Map<string, unknown[]> }>()
  const add = (v: Obj, group?: string) => {
    if (!isObj(v.properties)) return
    for (const [name, sub] of Object.entries(v.properties)) {
      let d = defs.get(name)
      if (!d) defs.set(name, d = { all: [], any: new Map() })
      let list = d.all
      if (group) {
        list = d.any.get(group) ?? []
        d.any.set(group, list)
      }
      const c = canonical(sub)
      if (!list.some((s) => canonical(s) === c)) list.push(sub)
    }
  }
  // `loose` is set when a variant that may match anything (`true`) or one cut off by the budget
  // was skipped: an alternative then exists that requires nothing we know of.
  let loose = false
  const variants = (list: unknown[]) =>
    list.flatMap((v) => {
      if (!isObj(v)) {
        // A boolean variant (true/false) constrains nothing a flat object can express.
        budget.lossy.add("variant_keywords")
        if (v !== false) loose = true
        return []
      }
      if (budget.left <= 0) {
        budget.lossy.add("budget")
        loose = true
        return []
      }
      budget.left--
      const r = resolveRef(v, root, budget.lossy)
      const dropped = Object.keys(r).some((k) =>
        !HARMLESS.has(k) && k !== "$ref" && !COMBINATORS.includes(k)
      )
      if (dropped || (own(r, "type") && r.type !== "object")) budget.lossy.add("variant_keywords")
      if (!hasCombinator(r)) return [r]
      if (depth + 1 >= MAX_NESTING) {
        budget.lossy.add("nesting")
        return [r]
      }
      return [flattenSchema(r, root, depth + 1, budget)]
    })
  const listed = (k: string) => (Array.isArray(schema[k]) ? (schema[k] as unknown[]) : [])
  add(schema)
  const required = new Set(strings(schema.required))
  // A $ref beside the combinators (2019-09+) applies to every instance, like an allOf part.
  const base = typeof schema.$ref === "string" ? [{ $ref: schema.$ref }] : []
  for (const v of variants([...base, ...listed("allOf")])) {
    add(v)
    for (const r of strings(v.required)) required.add(r)
  }
  const shapes: string[] = []
  for (const k of ["anyOf", "oneOf"]) {
    loose = false
    const vs = variants(listed(k))
    if (!vs.length) continue
    // A skipped `true` or cut-off alternative requires nothing: no common fields, no hint.
    if (loose) {
      for (const v of vs) add(v, k)
      continue
    }
    for (const v of vs) add(v, k)
    // A field is required only when every alternative requires it.
    const reqs = vs.map((v) => new Set(strings(v.required)))
    for (const r of reqs[0]) if (reqs.every((s) => s.has(r))) required.add(r)
    // Keyed by the sorted names (["a","b"] and ["b","a"] are one shape), shown in schema order.
    const shown = new Map<string, string>()
    for (const s of reqs) {
      const key = [...s].sort().join("+")
      if (!shown.has(key)) shown.set(key, [...s].join("+"))
    }
    const alts = [...shown.values()]
    // An alternative that requires nothing makes every listed shape optional: no hint then.
    if (alts.length > 1 && !alts.includes("")) {
      const more = alts.length > MAX_SHAPES ? " | …" : ""
      const gloss = k === "oneOf" ? "exactly one of" : "at least one of"
      shapes.push(`${gloss}: ${alts.slice(0, MAX_SHAPES).join(" | ")}${more}`)
    }
  }
  const properties: Obj = {}
  for (const [name, d] of defs) {
    const parts: unknown[] = []
    if (d.all.length) parts.push(d.all.length > 1 ? { allOf: d.all } : d.all[0])
    for (const list of d.any.values()) {
      const part = list.length > 1 ? { anyOf: list } : list[0]
      const c = canonical(part)
      if (!parts.some((p) => canonical(p) === c)) parts.push(part)
    }
    put(properties, name, parts.length > 1 ? { allOf: parts } : parts[0])
  }
  out.type = "object"
  out.properties = properties
  const kept = [...required].filter((r) => own(properties, r))
  if (kept.length) out.required = kept
  else delete out.required
  if (shapes.length) {
    let note = `Required fields, ${shapes.join("; ")}.`
    if (note.length > MAX_NOTE) note = `${note.slice(0, MAX_NOTE - 1)}…`
    out.description = typeof out.description === "string" && out.description
      ? `${out.description} ${note}`
      : note
  }
  return out
}

function thinkingFor(upstream: string, format?: Obj): Obj {
  if (!ALWAYS_THINKS.has(upstream)) return {}
  if (THINKING_OFF.has(upstream) && format?.type !== "json_schema") {
    return { thinking: { type: "disabled" } }
  }
  return { thinking: { type: "adaptive", display: "summarized" } }
}
const EPHEMERAL = { type: "ephemeral" }
// Tools and system change only with a release or persona, so they outlive a 5-minute gap between
// turns: 2x write once an hour beats 1.25x after every pause. Longer TTLs must precede shorter ones,
// which the tools -> system -> messages order guarantees.
const EPHEMERAL_1H = { type: "ephemeral", ttl: "1h" }
// Anthropic's ephemeral cache lives this long after its last use. Sticky routing must not outlive it.
export const CACHE_TTL_SECONDS = 300
const CACHEABLE = ["text", "image", "tool_use", "tool_result"]

export const CARRY_FORMAT = "boss-ai.anthropic.v1"
// Lets a replay whose history was edited drop the stale thinking instead of failing (400).
export const THINKING_BINDING_BETA = "thinking-binding-controls-2026-08-01"
const THINKING = ["thinking", "redacted_thinking"]
const CARRIED = ["text", "tool_use", ...THINKING]

/** The `reasoning_details` that carry [blocks], or undefined when no signed thinking is in it. */
export function encodeCarry(blocks: Obj[]): Obj[] | undefined {
  const kept = blocks.filter((b) =>
    CARRIED.includes(String(b.type)) && (b.type !== "thinking" || !!b.signature)
  )
  // Only a tool round is replayed (a final answer is not), so only it carries.
  if (!kept.some((b) => b.type === "tool_use")) return undefined
  if (!kept.some((b) => THINKING.includes(String(b.type)))) return undefined
  return [{
    type: "reasoning.encrypted",
    format: CARRY_FORMAT,
    index: 0,
    data: JSON.stringify(kept),
  }]
}

// The carried content, only when it still matches what the client sent: the same text (outer
// whitespace aside) and the same tool names in the same order. Clients may renumber tool call
// ids (Max does), so each tool_use takes the client's id, which its tool_result names. The
// thinking stays valid: a block's signature covers what precedes it, not the calls after it.
// Anything else is ignored and the turn is rebuilt without thinking.
function carried(m: Obj, text: string, calls: Obj[]): Obj[] | undefined {
  if (!Array.isArray(m.reasoning_details)) return undefined
  const entry = (m.reasoning_details as unknown[]).map((d) => object(d)).find((d) =>
    d.format === CARRY_FORMAT && typeof d.data === "string"
  )
  if (!entry) return undefined
  let blocks: unknown
  try {
    blocks = JSON.parse(String(entry.data))
  } catch {
    return undefined
  }
  if (!Array.isArray(blocks) || !blocks.every((b) => CARRIED.includes(String(object(b).type)))) {
    return undefined
  }
  const content = blocks as Obj[]
  const uses = content.filter((b) => b.type === "tool_use")
  const sameText = content.filter((b) => b.type === "text").map((b) => String(b.text ?? ""))
    .join("").trim() === text.trim()
  const sameCalls = uses.length === calls.length &&
    uses.every((b, i) => b.name === calls[i].name)
  if (!sameText || !sameCalls) return undefined
  let call = 0
  return content.map((b) => b.type === "tool_use" ? { ...b, id: calls[call++].id } : b)
}

// Anthropic ids allow [a-zA-Z0-9_-] only; the same mapping applies to tool_use and tool_result.
const safeId = (id: unknown) => String(id).replace(/[^a-zA-Z0-9_-]/g, "_")

function texts(content: unknown): Obj[] {
  if (typeof content === "string") return content ? [{ type: "text", text: content }] : []
  if (!Array.isArray(content)) return []
  return (content as Obj[]).filter((p) => p.type === "text" && p.text).map((p) => ({
    type: "text",
    text: p.text,
  }))
}

function userBlocks(content: unknown): Obj[] {
  if (!Array.isArray(content)) return texts(content)
  const out: Obj[] = []
  for (const p of content as Obj[]) {
    if (p.type === "text") {
      if (p.text) out.push({ type: "text", text: p.text })
      continue
    }
    const m = /^data:(image\/(?:png|jpeg|webp));base64,(.+)$/.exec(
      String(object(p.image_url).url),
    )
    if (!m) throw invalid("image_format_unsupported")
    out.push({ type: "image", source: { type: "base64", media_type: m[1], data: m[2] } })
  }
  return out
}

export function anthropicMessages(
  input: Obj[],
  replay = false,
): { system: Obj[]; messages: Obj[]; replayed: number } {
  let replayed = 0
  const system: Obj[] = []
  const messages: Obj[] = []
  const push = (role: string, blocks: Obj[]) => {
    if (!blocks.length) return
    const last = messages.at(-1)
    if (!last || last.role !== role) return void messages.push({ role, content: blocks })
    // Same-role neighbours merge so roles alternate; tool_results must lead a user turn.
    const all = [...last.content as Obj[], ...blocks]
    last.content = role === "user"
      ? [
        ...all.filter((b) => b.type === "tool_result"),
        ...all.filter((b) => b.type !== "tool_result"),
      ]
      : all
  }
  const isSystem = (m: Obj) => m.role === "system" || m.role === "developer"
  let leading = true
  for (let i = 0; i < input.length; i++) {
    const m = input[i]
    if (isSystem(m)) {
      // Only the leading run is top-level `system`: a per-turn system message later on must not
      // change the cached prefix. Later ones stay in place, as a run merged into one note.
      if (leading) {
        system.push(...texts(m.content))
        continue
      }
      const note = [...texts(m.content)]
      while (i + 1 < input.length && isSystem(input[i + 1])) note.push(...texts(input[++i].content))
      if (!note.length) continue
      // The API accepts a mid-conversation system message only right after a user turn and either
      // last or before an assistant turn; anywhere else it becomes a note in the user turn.
      const next = input[i + 1]
      if (messages.at(-1)?.role === "user" && (!next || next.role === "assistant")) {
        messages.push({ role: "system", content: note })
      } else {
        push("user", note.map((b) => ({ ...b, text: `System note: ${b.text}` })))
      }
      continue
    }
    leading = false
    if (m.role === "user") push("user", userBlocks(m.content))
    else if (m.role === "assistant") {
      const blocks = texts(m.content)
      for (const value of (m.tool_calls as unknown[] | undefined) ?? []) {
        const f = object(object(value).function)
        let args: unknown = {}
        try {
          if (f.arguments !== "") args = object(JSON.parse(String(f.arguments)))
        } catch {
          throw invalid("tool_args_not_object")
        }
        blocks.push({
          type: "tool_use",
          id: safeId(object(value).id),
          name: f.name,
          input: args,
        })
      }
      const text = blocks.filter((b) => b.type === "text").map((b) => b.text).join("")
      const verbatim = replay
        ? carried(m, text, blocks.filter((b) => b.type === "tool_use"))
        : undefined
      if (verbatim) replayed += verbatim.filter((b) => THINKING.includes(String(b.type))).length
      push("assistant", verbatim ?? blocks)
    } else {
      const text = texts(m.content).map((b) => b.text).join("")
      push("user", [{
        type: "tool_result",
        tool_use_id: safeId(m.tool_call_id),
        ...(text ? { content: text } : {}),
      }])
    }
  }
  if (!messages.length) throw invalid("no_messages")
  return { system, messages, replayed }
}

// Content blocks that cannot carry cache_control (thinking, unknown types) are left unmarked.
// Tool definitions have no `type` and always can.
function markLast<T extends Obj>(blocks: T[], any = false, mark: Obj = EPHEMERAL): T[] {
  const last = blocks.length - 1
  if (last < 0 || !(any || CACHEABLE.includes(String(blocks[last].type)))) return blocks
  return blocks.map((b, i) => i === last ? { ...b, cache_control: mark } : b)
}

// At most four breakpoints, always: last tool and last system block (1 hour), the final message and
// the one before the most recent user turn (5 minutes; the previous request's write point, kept
// inside the 20-block lookback). Coinciding targets collapse; copies only, never in-place edits.
export function withAnthropicCache(
  tools: Obj[] | undefined,
  system: Obj[],
  messages: Obj[],
): { tools?: Obj[]; system: Obj[]; messages: Obj[] } {
  let user = -1
  messages.forEach((m, i) => {
    if (m.role === "user") user = i
  })
  // A mid-conversation system message is volatile and not marked: use the turn before it.
  const real = (i: number) => {
    while (i >= 0 && messages[i].role === "system") i--
    return i
  }
  const targets = new Set([real(messages.length - 1), real(user - 1)].filter((i) => i >= 0))
  return {
    ...(tools ? { tools: markLast(tools, true, EPHEMERAL_1H) } : {}),
    system: markLast(system, false, EPHEMERAL_1H),
    messages: messages.map((m, i) =>
      targets.has(i) ? { ...m, content: markLast(m.content as Obj[]) } : m
    ),
  }
}

function toolChoice(choice: unknown, parallel: unknown): Obj | undefined {
  let out: Obj | undefined
  if (choice === "auto") out = { type: "auto" }
  else if (choice === "none") return { type: "none" }
  // Opus 5.5+ / Sonnet 5.5+ (5.6 included) reject forced `any`/`tool`: required and named choices stay `auto`.
  else if (choice) out = { type: "auto" }
  if (parallel === false) out = { ...(out ?? { type: "auto" }), disable_parallel_tool_use: true }
  return out
}

export function anthropicRequest(a: {
  upstream: string
  stream: boolean
  max: number
  messages: Obj[]
  tools?: Obj[]
  toolChoice?: unknown
  parallel?: unknown
  format?: Obj
}): Obj {
  if (a.format?.type === "json_object") {
    throw new HttpError(
      400,
      "invalid_request",
      "response_format json_object is not supported by this model; use json_schema.",
    )
  }
  const thinking = thinkingFor(a.upstream, a.format)
  const on = object(thinking.thinking ?? {}).type === "adaptive"
  const converted = anthropicMessages(a.messages, on)
  const tools = a.tools?.map((t) => {
    const f = object(t.function)
    return {
      name: f.name,
      ...(f.description !== undefined ? { description: f.description } : {}),
      input_schema: anthropicInputSchema(f.parameters, f.name),
    }
  })
  const cached = withAnthropicCache(tools, converted.system, converted.messages)
  const choice = tools ? toolChoice(a.toolChoice, a.parallel) : undefined
  return {
    model: a.upstream,
    max_tokens: a.max,
    stream: a.stream,
    ...(converted.replayed
      ? {
        thinking: {
          ...object(thinking.thinking),
          block_binding: { prefix_mismatch_behavior: "drop_block" },
        },
      }
      : thinking),
    ...(cached.system.length ? { system: cached.system } : {}),
    messages: cached.messages,
    ...(cached.tools ? { tools: cached.tools } : {}),
    ...(choice ? { tool_choice: choice } : {}),
    ...(a.format?.type === "json_schema"
      ? {
        output_config: {
          format: { type: "json_schema", schema: object(a.format.json_schema).schema },
        },
      }
      : {}),
  }
}

function count(value: unknown): number | null {
  if (value === undefined || value === null) return 0
  return Number.isSafeInteger(value) && Number(value) >= 0 ? Number(value) : null
}

// prompt = input + cache reads + cache writes, so settlement keeps charging every token processed.
/** Replayed thinking blocks the API dropped (history edited or another model's), when reported. */
export function thinkingDropped(message: Obj): number {
  const t = message.input_transformations
  return Array.isArray(t) ? t.filter((x) => object(x).type === "thinking_dropped").length : 0
}

export function anthropicUsage(value: unknown, dropped = 0): Obj | null {
  if (!value || typeof value !== "object") return null
  const u = value as Obj
  const input = count(u.input_tokens), output = count(u.output_tokens)
  const read = count(u.cache_read_input_tokens), write = count(u.cache_creation_input_tokens)
  // The 1-hour part of the writes, priced higher (see costUsd).
  const creation = u.cache_creation && typeof u.cache_creation === "object"
    ? u.cache_creation as Obj
    : {}
  const hour = count(creation.ephemeral_1h_input_tokens)
  if (
    input === null || output === null || read === null || write === null || hour === null ||
    u.input_tokens === undefined || u.output_tokens === undefined
  ) return null
  const prompt = input + read + write
  if (!Number.isSafeInteger(prompt + output)) return null
  return {
    prompt_tokens: prompt,
    completion_tokens: output,
    total_tokens: prompt + output,
    prompt_tokens_details: {
      cached_tokens: read,
      cache_write_tokens: write,
      ...(hour ? { cache_write_1h_tokens: Math.min(hour, write) } : {}),
      ...(dropped ? { thinking_dropped: dropped } : {}),
    },
  }
}

const FINISH: Record<string, string> = {
  end_turn: "stop",
  stop_sequence: "stop",
  pause_turn: "stop",
  max_tokens: "length",
  tool_use: "tool_calls",
  refusal: "content_filter",
}
const finishReason = (reason: unknown) => FINISH[String(reason)] ?? "stop"

export function anthropicCompletion(value: Obj, model: string, id: string): Obj {
  if (value.type === "error" || value.error || value.type !== "message") {
    throw new HttpError(502, "upstream_error", "The model could not complete this request.")
  }
  const blocks = Array.isArray(value.content) ? value.content.map((value) => object(value)) : []
  const text = blocks.filter((b) => b.type === "text").map((b) => String(b.text ?? "")).join("")
  const carry = encodeCarry(blocks)
  const calls = blocks.filter((b) => b.type === "tool_use").map((b) => ({
    id: b.id,
    type: "function",
    function: { name: b.name, arguments: JSON.stringify(b.input ?? {}) },
  }))
  return {
    id,
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [{
      index: 0,
      message: {
        role: "assistant",
        content: text || null,
        ...(calls.length ? { tool_calls: calls } : {}),
        ...(carry ? { reasoning_details: carry } : {}),
      },
      finish_reason: finishReason(value.stop_reason),
    }],
    usage: anthropicUsage(value.usage, thinkingDropped(value)),
  }
}

export class AnthropicStream {
  finished = false
  tokens: number | null = null
  usage: Obj | null = null
  /** input + cache tokens from message_start, known before any output. */
  promptTokens: number | null = null
  private start: Obj = {}
  private stop: unknown
  private tools = new Map<number, number>()
  private dropped = 0
  // Every content block as it arrives, rebuilt for the carry; tool input JSON accumulates as text.
  private blocks = new Map<number, Obj>()
  private inputs = new Map<number, string>()
  // Tool blocks that streamed argument text; one with none gets "{}" at its stop.
  private argued = new Set<number>()
  constructor(
    private model: string,
    private id: string,
    private created: number,
  ) {}
  private chunk(delta: Obj, finish: string | null = null): Obj {
    return {
      id: this.id,
      object: "chat.completion.chunk",
      created: this.created,
      model: this.model,
      choices: [{ index: 0, delta: { role: "assistant", ...delta }, finish_reason: finish }],
    }
  }
  private content(): Obj[] {
    return [...this.blocks.entries()].sort(([a], [b]) => a - b).map(([i, b]) => {
      if (b.type !== "tool_use") return b
      const raw = this.inputs.get(i) ?? ""
      try {
        return { ...b, input: raw ? JSON.parse(raw) : {} }
      } catch {
        return { ...b, type: "unparsed" } // never carried
      }
    })
  }
  accept(e: Obj): Obj[] {
    switch (e.type) {
      case "message_start":
        this.dropped = thinkingDropped(object(e.message))
        this.start = object(object(e.message).usage ?? {})
        this.promptTokens = Number(anthropicUsage(this.start)?.prompt_tokens ?? NaN)
        if (!Number.isFinite(this.promptTokens)) this.promptTokens = null
        return [this.chunk({ content: "" })]
      case "content_block_start": {
        const block = object(e.content_block)
        this.blocks.set(Number(e.index), { ...block })
        if (block.type !== "tool_use") return []
        const index = this.tools.size
        this.tools.set(Number(e.index), index)
        return [this.chunk({
          tool_calls: [{
            index,
            id: block.id,
            type: "function",
            function: { name: block.name, arguments: "" },
          }],
        })]
      }
      case "content_block_delta": {
        const d = object(e.delta)
        const block = this.blocks.get(Number(e.index))
        if (block && d.type === "text_delta") block.text = String(block.text ?? "") + (d.text ?? "")
        if (block && d.type === "thinking_delta") {
          block.thinking = String(block.thinking ?? "") + (d.thinking ?? "")
        }
        if (block && d.type === "signature_delta") {
          block.signature = String(block.signature ?? "") + (d.signature ?? "")
        }
        if (d.type === "input_json_delta") {
          const at = Number(e.index)
          this.inputs.set(at, (this.inputs.get(at) ?? "") + String(d.partial_json ?? ""))
        }
        if (d.type === "text_delta") return [this.chunk({ content: String(d.text ?? "") })]
        if (d.type === "thinking_delta") {
          return d.thinking ? [this.chunk({ reasoning_content: String(d.thinking) })] : []
        }
        if (d.type !== "input_json_delta") return []
        const index = this.tools.get(Number(e.index))
        if (index === undefined) throw new Error("Unknown tool")
        const text = String(d.partial_json ?? "")
        if (!text) return []
        this.argued.add(index)
        return [this.chunk({ tool_calls: [{ index, function: { arguments: text } }] })]
      }
      case "content_block_stop": {
        // A tool without parameters streams no JSON; "" is not valid arguments for OpenAI clients.
        const index = this.tools.get(Number(e.index))
        if (index === undefined || this.argued.has(index)) return []
        this.argued.add(index)
        return [this.chunk({ tool_calls: [{ index, function: { arguments: "{}" } }] })]
      }
      case "message_delta": {
        this.stop = object(e.delta).stop_reason
        // Cumulative: fields reported here replace those from message_start.
        this.usage = anthropicUsage({ ...this.start, ...object(e.usage ?? {}) }, this.dropped)
        if (this.usage) this.tokens = Number(this.usage.total_tokens)
        return []
      }
      case "message_stop": {
        this.finished = true
        const carry = encodeCarry(this.content())
        return [
          ...(carry ? [this.chunk({ reasoning_details: carry })] : []),
          this.chunk({}, finishReason(this.stop)),
          ...(this.usage
            ? [{
              id: this.id,
              object: "chat.completion.chunk",
              created: this.created,
              model: this.model,
              choices: [],
              usage: this.usage,
            }]
            : []),
        ]
      }
      default:
        return []
    }
  }
}

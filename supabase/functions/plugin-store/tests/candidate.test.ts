/**
 * Release candidates through the routes: create, verify, promote, withdraw and read, with the hooks each one sends.
 *
 * The plugin_candidate_* functions hold the state rules in SQL and are tested against a real database in
 * supabase/tests/plugin_release_candidates_test.sql; the fake here gives the same answers so the routes are tested on
 * what they own: who may call, what is verified before a transition, what is signed, and what is announced.
 */
import { assert, assertEquals, assertExists, assertStringIncludes } from "@std/assert"
import { OpenAPIHono } from "@hono/zod-openapi"
import type { SupabaseClient } from "@supabase/supabase-js"
import type { PluginStoreContext } from "../types/context.ts"
import browse from "../routes/browse.ts"
import candidate from "../routes/candidate.ts"
import { sha256Hex } from "../services/max-app.ts"
import { hmacSha256Hex } from "../utils/webhook.ts"
import { generateApiKey } from "../utils/api-key.ts"
import { text, zip } from "./max-app-fixtures.ts"

type Row = Record<string, unknown>

const PLUGIN = "ai.rever.boss.plugin.dynamic.max"
const PLUGIN_UUID = "77777777-7777-4777-8777-777777777777"
const AUTHOR = "11111111-1111-4111-8111-111111111111"
const OUTSIDER = "33333333-3333-4333-8333-333333333333"
const ORG = "66666666-6666-4666-8666-666666666666"
const COMMIT = "c".repeat(40)
const MERGED_AT = 1798000000000
const SECRET = "test-secret-0123456789-0123456789-ab"

const manifest = (over: Row = {}) => ({
  manifestVersion: 1, pluginId: PLUGIN, displayName: "Max", version: "1.2.42", apiVersion: "1.0", mainClass: "x.Y",
  type: "tab", minBossVersion: "9.0.0", requiredPermissions: ["max.use"], definedPermissions: [{ name: "max.use" }], ...over,
})
const jarOf = (m: Row = manifest(), extra: Array<[string, Uint8Array]> = []) =>
  zip([["META-INF/boss-plugin/plugin.json", text(JSON.stringify(m))], ...extra])

class FakeStore {
  plugin: Row = {
    id: PLUGIN_UUID, plugin_id: PLUGIN, author_id: AUTHOR, org_id: ORG, kind: "plugin", published: true,
  }
  candidates: Row[] = []
  versions: Row[] = []
  objects = new Map<string, Uint8Array>()
  removed: string[] = []
  rpcs: Array<{ fn: string; args: Row }> = []
  hooks: Row[] = []
  keyScopes = ["publish"]
  stalePaths: string[] = []

  rpc(fn: string, args: Row): { data: unknown; error: null } {
    this.rpcs.push({ fn, args })
    const c = this.candidates.find((x) => x.id === args.p_candidate_id)
    const live = this.candidates.find((x) =>
      x.state !== "withdrawn" && x.version === args.p_version && x.sha256 === args.p_sha256 && x.commit_sha === args.p_commit)
    const answer = (data: unknown) => ({ data, error: null })
    switch (fn) {
      case "validate_plugin_api_key":
        return answer([{ key_id: "key-1", user_id: AUTHOR, scopes: this.keyScopes, org_id: null }])
      case "plugin_candidate_create": {
        if (live) return answer({ candidate: { ...live }, created: false, removed: [] })
        if (this.versions.some((v) => v.version === args.p_version)) return answer({ error: "version_exists", removed: [] })
        const id = crypto.randomUUID()
        const row: Row = {
          id, plugin_id: PLUGIN_UUID, version: args.p_version, sha256: args.p_sha256, jar_size: args.p_jar_size,
          repo: args.p_repo, commit_sha: args.p_commit, merged_at: args.p_merged_at, state: "uploading",
          jar_path: `candidates/${PLUGIN}/${args.p_version}/${id}.jar`, manifest: null, version_id: null,
          created_at: new Date().toISOString(), ready_at: null, expires_at: null,
        }
        this.candidates.push(row)
        return answer({ candidate: { ...row }, created: true, removed: this.stalePaths })
      }
      case "plugin_candidate_ready":
        if (c!.state !== "uploading") return answer({ candidate: { ...c }, changed: false })
        Object.assign(c!, {
          state: "ready", manifest: args.p_manifest, jar_size: args.p_jar_size, ready_at: new Date().toISOString(),
          expires_at: new Date(Date.now() + 86_400_000).toISOString(),
        })
        return answer({ candidate: { ...c }, changed: true })
      case "plugin_candidate_promote": {
        if (c!.sha256 !== args.p_sha256) return answer({ error: "sha256_mismatch" })
        if (c!.state === "promoted") return answer({ candidate: { ...c }, changed: false })
        if (c!.state === "withdrawn") return answer({ error: "candidate_withdrawn" })
        if (c!.state !== "ready") return answer({ error: "candidate_not_ready" })
        const version_id = crypto.randomUUID()
        this.versions.push({
          id: version_id, version: c!.version, sha256: c!.sha256, jar_path: c!.jar_path, signature: args.p_signature,
          changelog: args.p_changelog,
        })
        Object.assign(c!, { state: "promoted", version_id })
        return answer({ candidate: { ...c }, changed: true })
      }
      case "plugin_candidate_withdraw": {
        if (c!.state === "promoted") return answer({ error: "already_promoted" })
        if (c!.state === "withdrawn") return answer({ candidate: { ...c }, changed: false, was_ready: false })
        const was_ready = c!.state === "ready"
        c!.state = "withdrawn"
        return answer({ candidate: { ...c }, changed: true, was_ready })
      }
      case "user_can_publish_org_plugin":
      case "user_has_permission":
        return answer(args.p_user_id === AUTHOR)
      case "get_my_organisations":
        return answer({ success: true, data: [] })
      case "register_plugin_permission":
        return answer({ success: true })
      default:
        return answer(null)
    }
  }

  from(table: string) {
    const tables: Record<string, Row[]> = {
      plugins: [this.plugin], plugin_release_candidates: this.candidates, plugin_versions: this.versions,
      users: [{ id: AUTHOR, email: "" }], permissions: [],
    }
    let rows = [...(tables[table] ?? [])]
    let deleting = false
    const chain: Record<string, unknown> = {}
    const same = () => chain
    Object.assign(chain, {
      select: same, limit: same, or: same, order: same, in: same, lt: same,
      delete: () => ((deleting = true), chain),
      eq: (k: string, v: unknown) => ((rows = rows.filter((r) => r[k] === v)), chain),
      gt: (k: string, v: string) => ((rows = rows.filter((r) => String(r[k]) > v)), chain),
      single: () => Promise.resolve(rows[0]
        ? { data: { ...rows[0] }, error: null }
        : { data: null, error: { code: "PGRST116", message: "none" } }),
      maybeSingle: () => Promise.resolve({ data: rows[0] ? { ...rows[0] } : null, error: null }),
      // The only delete is the reaper of unfinished version rows, and this store never has one.
      then: (ok: (v: unknown) => unknown) =>
        Promise.resolve({ data: deleting ? [] : rows.map((r) => ({ ...r })), error: null }).then(ok),
    })
    return chain
  }

  client(): SupabaseClient {
    const signed = (p: string) => Promise.resolve({ data: { signedUrl: `https://storage.test/${p}` }, error: null })
    return {
      auth: {
        getUser: (token: string) => {
          const sub = JSON.parse(atob(token.split(".")[1])).sub
          return Promise.resolve({ data: { user: { id: sub, email: "" } }, error: null })
        },
      },
      rpc: (fn: string, args: Row = {}) => Promise.resolve(this.rpc(fn, args)),
      from: (t: string) => this.from(t),
      storage: {
        from: () => ({
          createSignedUrl: signed,
          createSignedUploadUrl: (p: string) => signed(`upload/${p}`),
          remove: (paths: string[]) => {
            paths.forEach((p) => this.objects.delete(p))
            this.removed.push(...paths)
            return Promise.resolve({ data: [], error: null })
          },
        }),
      },
    } as unknown as SupabaseClient
  }

  fetch(input: string | URL | Request, init?: RequestInit): Promise<Response> {
    const url = String(input instanceof Request ? input.url : input)
    if (url === "https://core.test/releases/hook") {
      this.hooks.push(JSON.parse(String(init?.body)))
      return Promise.resolve(new Response(null, { status: 202 }))
    }
    const body = this.objects.get(url.replace("https://storage.test/", ""))
    if (!body) return Promise.resolve(new Response("missing", { status: 404 }))
    const m = ((init?.headers as Record<string, string> | undefined)?.Range ?? "").match(/bytes=(\d+)-(\d+)/)
    const part = m ? body.slice(+m[1], Math.min(+m[2], body.length - 1) + 1) : body.slice()
    return Promise.resolve(new Response(init?.method === "HEAD" ? null : part, {
      status: m ? 206 : 200, headers: { "Content-Length": String(part.length) },
    }))
  }
}

const jwt = (sub: string) =>
  ({ Authorization: `Bearer ${btoa("{}")}.${btoa(JSON.stringify({ sub, user_permissions: ["plugins.create"] }))}.s` })

type Call = (method: string, path: string, body?: unknown, headers?: Record<string, string>) =>
  Promise<{ status: number; body: Row }>

/** A store with the hook configured, and a caller that is the plugin's author unless it says otherwise. */
async function withStore(fn: (store: FakeStore, call: Call) => Promise<void>) {
  const store = new FakeStore()
  const app = new OpenAPIHono<{ Variables: PluginStoreContext }>()
  app.use("*", async (ctx, next) => {
    ctx.set("supabase", store.client())
    await next()
  })
  app.route("/", candidate)
  app.route("/", browse)
  const original = globalThis.fetch
  globalThis.fetch = ((i: string, o?: RequestInit) => store.fetch(i, o)) as typeof fetch
  Deno.env.set("PLUGIN_STORE_WEBHOOK_URL", "https://core.test/releases/hook")
  Deno.env.set("PLUGIN_STORE_WEBHOOK_SECRET", SECRET)
  const call: Call = async (method, path, body, headers = jwt(AUTHOR)) => {
    const response = await app.request(path, {
      method,
      headers: { ...headers, ...(body ? { "Content-Type": "application/json" } : {}) } as Record<string, string>,
      body: body ? JSON.stringify(body) : undefined,
    })
    const answer = await response.json()
    await new Promise((r) => setTimeout(r, 5)) // the hook leaves after the response
    return { status: response.status, body: answer }
  }
  try {
    await fn(store, call)
  } finally {
    globalThis.fetch = original
    Deno.env.delete("PLUGIN_STORE_WEBHOOK_URL")
    Deno.env.delete("PLUGIN_STORE_WEBHOOK_SECRET")
  }
}

async function request(jar: Uint8Array, over: Row = {}): Promise<Row> {
  return {
    pluginId: PLUGIN, version: "1.2.42", sha256: await sha256Hex(jar), jarSize: jar.length,
    repo: "risa-labs-inc/boss-plugin-max", commit: COMMIT, mergedAt: MERGED_AT, ...over,
  }
}

/** Create and upload; the object lands where the upload URL points. */
async function uploaded(store: FakeStore, call: Call, jar = jarOf(), over: Row = {}): Promise<string> {
  const created = await call("POST", "/candidate", await request(jar, over))
  assertEquals(created.status, 201, JSON.stringify(created.body))
  store.objects.set((created.body.uploadUrl as string).replace("https://storage.test/upload/", ""), jar)
  return created.body.candidateId as string
}

Deno.test("a green build: create, ready, promote - the same bytes, and each step announced", async () => {
  await withStore(async (store, call) => {
    const jar = jarOf()
    const sha256 = await sha256Hex(jar)
    const id = await uploaded(store, call, jar)
    assertEquals(store.hooks, [], "nothing is announced before the bytes are verified")

    const ready = await call("POST", `/candidate/${id}/ready`)
    assertEquals([ready.status, ready.body.state, ready.body.sha256], [200, "ready", sha256])
    assertExists(ready.body.expiresAt)
    assertEquals(store.versions, [], "a candidate is not a version")
    assertEquals(store.hooks, [{
      v: 1, kind: "candidate", plugin: PLUGIN, version: "1.2.42", sha256,
      download_url: `https://storage.test/${store.candidates[0].jar_path}`, merge_sha: COMMIT, merged_at: MERGED_AT,
    }])

    const promoted = await call("POST", `/candidate/${id}/promote`, { sha256: sha256.toUpperCase(), changelog: "Notes" })
    assertEquals([promoted.status, promoted.body.state, promoted.body.version, promoted.body.sha256],
      [200, "promoted", "1.2.42", sha256])
    assertEquals(promoted.body.versionId, store.versions[0].id)
    assertEquals(store.versions[0].jar_path, store.candidates[0].jar_path, "no bytes were copied")
    assertEquals(store.hooks[1], {
      v: 1, kind: "publish", plugin: PLUGIN, version: "1.2.42", sha256, merge_sha: COMMIT, merged_at: MERGED_AT, hotfix: false,
    })
    assert(store.rpcs.some((r) => r.fn === "register_plugin_permission" && r.args.p_name === "max.use"))
  })
})

Deno.test("every step can be repeated: one candidate, one version, each hook once", async () => {
  await withStore(async (store, call) => {
    const jar = jarOf()
    const id = await uploaded(store, call, jar)
    const again = await call("POST", "/candidate", await request(jar))
    assertEquals([again.status, again.body.candidateId, again.body.state], [200, id, "uploading"])
    assertExists(again.body.uploadUrl)

    for (let i = 0; i < 2; i++) assertEquals((await call("POST", `/candidate/${id}/ready`)).status, 200)
    const body = { sha256: await sha256Hex(jar) }
    const first = await call("POST", `/candidate/${id}/promote`, body)
    const second = await call("POST", `/candidate/${id}/promote`, body)
    assertEquals(second, first)

    // A full rerun after the release: same answer, nothing to upload.
    const rerun = await call("POST", "/candidate", await request(jar))
    assertEquals([rerun.status, rerun.body.state, rerun.body.uploadUrl], [200, "promoted", undefined])
    assertEquals((await call("POST", `/candidate/${id}/ready`)).body.state, "promoted")
    assertEquals([store.candidates.length, store.versions.length], [1, 1])
    assertEquals(store.hooks.map((h) => h.kind), ["candidate", "publish"])
  })
})

Deno.test("a red build: withdrawn, announced once, its jar deleted, and it can never be promoted", async () => {
  await withStore(async (store, call) => {
    const jar = jarOf()
    const id = await uploaded(store, call, jar)
    await call("POST", `/candidate/${id}/ready`)
    for (let i = 0; i < 2; i++) {
      const w = await call("POST", `/candidate/${id}/withdraw`, { reason: "tests_failed" })
      assertEquals([w.status, w.body.state], [200, "withdrawn"])
    }
    assertEquals(store.hooks.map((h) => h.kind), ["candidate", "withdraw"])
    assertEquals(store.objects.size, 0)
    const p = await call("POST", `/candidate/${id}/promote`, { sha256: await sha256Hex(jar) })
    assertEquals([p.status, p.body.code], [409, "candidate_withdrawn"])
    assertEquals(store.versions, [])
    assertEquals(((await call("GET", `/candidate/${id}`)).body.candidate as Row).downloadUrl, undefined)
    // The next merge may use the same version number again.
    await uploaded(store, call, jar, { commit: "d".repeat(40) })
  })
})

Deno.test("withdrawing one that never became ready tells nobody", async () => {
  await withStore(async (store, call) => {
    const id = await uploaded(store, call)
    assertEquals((await call("POST", `/candidate/${id}/withdraw`, { reason: "cancelled" })).status, 200)
    assertEquals(store.hooks, [])
  })
})

Deno.test("ready: wrong bytes, another plugin's jar, a Max app and a missing upload are refused, unannounced", async () => {
  await withStore(async (store, call) => {
    const good = jarOf()
    const id = await uploaded(store, call, good)
    const path = store.candidates[0].jar_path as string
    store.objects.set(path, text("something else"))
    const bad = await call("POST", `/candidate/${id}/ready`)
    assertEquals([bad.status, bad.body.code], [400, "sha256_mismatch"])
    assert(!store.objects.has(path), "the wrong object is gone, so the upload can be done again")
    const missing = await call("POST", `/candidate/${id}/ready`)
    assertEquals([missing.status, missing.body.code], [502, "jar_unreadable"])
    store.objects.set(path, good)
    assertEquals((await call("POST", `/candidate/${id}/ready`)).status, 200)

    const refused: Array<[Uint8Array, string]> = [
      [jarOf(manifest({ version: "1.2.41" })), "manifest_mismatch"],
      [jarOf(manifest({ pluginId: "some.other.plugin" })), "manifest_mismatch"],
      [jarOf(manifest(), [["META-INF/max-app/app.json", text("{}")]]), "max_app_in_plugin"],
      [jarOf(manifest({ definedPermissions: [] })), "permissions_undefined"],
    ]
    for (const [jar, code] of refused) {
      const other = await uploaded(store, call, jar)
      const answer = await call("POST", `/candidate/${other}/ready`)
      assertEquals([answer.status, answer.body.code], [400, code])
    }
    assertEquals(store.hooks.length, 1)
  })
})

Deno.test("promote and withdraw refuse out of order, with codes", async () => {
  await withStore(async (store, call) => {
    const jar = jarOf()
    const sha256 = await sha256Hex(jar)
    const id = await uploaded(store, call, jar)
    assertEquals((await call("POST", `/candidate/${id}/promote`, { sha256 })).body.code, "candidate_not_ready")
    await call("POST", `/candidate/${id}/ready`)
    const wrong = await call("POST", `/candidate/${id}/promote`, { sha256: "0".repeat(64) })
    assertEquals([wrong.status, wrong.body.code], [409, "sha256_mismatch"])
    await call("POST", `/candidate/${id}/promote`, { sha256 })
    const late = await call("POST", `/candidate/${id}/withdraw`, { reason: "manual" })
    assertEquals([late.status, late.body.code], [409, "already_promoted"])
    const taken = await call("POST", "/candidate", await request(jar, { commit: "d".repeat(40) }))
    assertEquals([taken.status, taken.body.code], [409, "version_exists"])
    const none = await call("POST", `/candidate/${crypto.randomUUID()}/ready`)
    assertEquals([none.status, none.body.code], [404, "candidate_not_found"])
  })
})

Deno.test("create: unknown plugins and Max apps are refused, and abandoned jars are deleted", async () => {
  await withStore(async (store, call) => {
    const unknown = await call("POST", "/candidate", await request(jarOf(), { pluginId: "not.there" }))
    assertEquals([unknown.status, unknown.body.code], [404, "plugin_not_found"])
    store.stalePaths = ["candidates/old.jar"]
    await uploaded(store, call)
    assertEquals(store.removed, ["candidates/old.jar"])
    store.plugin.kind = "max-app"
    const app = await call("POST", "/candidate", await request(jarOf()))
    assertEquals([app.status, app.body.code], [400, "max_app_unsupported"])
    const huge = await call("POST", "/candidate", await request(jarOf(), { jarSize: 50 * 1024 * 1024 + 1 }))
    assertEquals(huge.status, 400)
    assertStringIncludes(huge.body.error as string, "jarSize")
  })
})

Deno.test("every write needs a publisher of this plugin; CI's key works and is audited", async () => {
  await withStore(async (store, call) => {
    const jar = jarOf()
    const body = await request(jar)
    const id = await uploaded(store, call, jar)
    const writes: Array<[string, unknown]> = [
      ["/candidate", body], [`/candidate/${id}/ready`, undefined],
      [`/candidate/${id}/promote`, { sha256: body.sha256 }], [`/candidate/${id}/withdraw`, { reason: "manual" }],
    ]
    // The provisioner's signature reads and nothing more.
    const ts = String(Math.floor(Date.now() / 1000))
    for (const [path, payload] of writes) {
      const signed = { "X-Boss-Timestamp": ts, "X-Boss-Signature": `v1=${await hmacSha256Hex(SECRET, `v1:${ts}:GET:${path}`)}` }
      assertEquals((await call("POST", path, payload, {})).status, 401, `${path} anonymous`)
      assertEquals((await call("POST", path, payload, signed)).status, 401, `${path} signed`)
      assertEquals((await call("POST", path, payload, jwt(OUTSIDER))).status, 403, `${path} outsider`)
    }
    const key = { "X-API-Key": generateApiKey() }
    store.keyScopes = ["finalize"]
    assertEquals((await call("POST", `/candidate/${id}/ready`, undefined, key)).status, 403)
    store.keyScopes = ["publish"]
    assertEquals((await call("POST", `/candidate/${id}/ready`, undefined, key)).status, 200)
    assert(store.rpcs.some((r) => r.fn === "log_api_key_action" && r.args.p_action === "candidate_ready"))
  })
})

Deno.test("reads: the provisioner's signature or a publisher; the list has no download URL and hides expired ones", async () => {
  await withStore(async (store, call) => {
    const id = await uploaded(store, call)
    const signed = async (path: string) => {
      const ts = String(Math.floor(Date.now() / 1000))
      return call("GET", path, undefined, {
        "X-Boss-Timestamp": ts,
        "X-Boss-Signature": `v1=${await hmacSha256Hex(SECRET, `v1:${ts}:GET:${path}`)}`,
      })
    }
    assertEquals(((await signed(`/candidate/${id}`)).body.candidate as Row).downloadUrl, undefined, "not verified yet")
    await call("POST", `/candidate/${id}/ready`)

    const one = (await signed(`/candidate/${id}`)).body.candidate as Row
    assertEquals([one.candidateId, one.pluginId, one.state, one.commit], [id, PLUGIN, "ready", COMMIT])
    assertEquals(one.downloadUrl, `https://storage.test/${store.candidates[0].jar_path}`)
    assert(!("manifest" in one) && !("jar_path" in one))

    const path = `/candidate?pluginId=${PLUGIN}&state=ready`
    const list = (await signed(path)).body.candidates as Row[]
    assertEquals(list.map((c) => c.candidateId), [id])
    assertEquals(list[0].downloadUrl, undefined)
    store.candidates[0].expires_at = "2020-01-01T00:00:00.000Z"
    assertEquals((await signed(path)).body.candidates, [])

    assertEquals((await call("GET", path, undefined, {})).status, 401)
    assertEquals((await call("GET", `/candidate/${id}`, undefined, {})).status, 401)
    assertEquals((await call("GET", `/candidate/${id}`, undefined, jwt(OUTSIDER))).status, 403)
    assertEquals((await call("GET", `/candidate/${id}`)).status, 200)
    assertEquals((await call("GET", path)).status, 200)
  })
})

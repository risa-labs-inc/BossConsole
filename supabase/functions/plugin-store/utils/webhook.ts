/**
 * Release hooks: the store tells the provisioner about candidates and releases as they happen, so it does not have to
 * wait for its next poll.
 *
 * Contract: the hook format belongs to the provisioner (`POST /releases/hook`). Header X-Optimist-Timestamp is epoch
 * milliseconds and X-Optimist-Signature is `sha256=<hex HMAC-SHA256(secret, "<timestamp>.<raw body>")>`.
 *
 * Best effort by design: a hook never delays or fails a publish, and a lost one costs a poll interval. Bodies carry
 * ids, versions, hashes and times only - no names, changelog or error text.
 *
 * Configuration: PLUGIN_STORE_WEBHOOK_URL and PLUGIN_STORE_WEBHOOK_SECRET. With either missing nothing is sent, and
 * signed candidate reads (verifySignedRead) are refused.
 */

export type ReleaseHook =
  | {
    kind: "candidate"
    plugin: string
    version: string
    sha256: string
    download_url: string
    merge_sha: string
    merged_at?: number
  }
  | { kind: "withdraw"; plugin: string; version: string; sha256: string }
  | {
    kind: "publish"
    plugin: string
    version: string
    sha256: string
    merge_sha?: string
    merged_at?: number
    hotfix: false
  }

const ATTEMPT_TIMEOUT_MS = 5_000
/** Waits before attempts 2, 3 and 4. */
const RETRY_WAITS_MS = [1_000, 4_000, 10_000]
/** A secret shorter than this is a misconfiguration, not a secret. */
const MIN_SECRET_LENGTH = 16
const READ_WINDOW_SECONDS = 300

function hookSecret(): string | null {
  const secret = (Deno.env.get("PLUGIN_STORE_WEBHOOK_SECRET") ?? "").trim()
  return secret.length >= MIN_SECRET_LENGTH ? secret : null
}

export async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  const enc = new TextEncoder()
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"])
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(message)))
  return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("")
}

function constantTimeEquals(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let diff = 0
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i)
  return diff === 0
}

/** Worth another try: the receiver is busy, broken, or has not seen our commit yet (409 version_mismatch). */
const retryable = (status: number) => status === 409 || status === 429 || status >= 500

export interface DeliveryOptions {
  sleep?: (ms: number) => Promise<void>
  now?: () => number
}

/** Deliver one hook, with retries. Resolves to whether the receiver took it; never rejects. */
export async function deliverReleaseHook(
  hook: ReleaseHook,
  { sleep = (ms) => new Promise((r) => setTimeout(r, ms)), now = Date.now }: DeliveryOptions = {},
): Promise<boolean> {
  const url = Deno.env.get("PLUGIN_STORE_WEBHOOK_URL")
  const secret = hookSecret()
  if (!url || !secret) return false

  const body = JSON.stringify({ v: 1, ...hook })
  const label = `kind=${hook.kind} plugin=${hook.plugin} version=${hook.version}`
  for (let attempt = 0; ; attempt++) {
    let outcome: string
    let retry = true
    try {
      // Signed afresh each time: the receiver refuses old timestamps.
      const timestamp = String(now())
      const response = await fetch(url, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Optimist-Timestamp": timestamp,
          "X-Optimist-Signature": `sha256=${await hmacSha256Hex(secret, `${timestamp}.${body}`)}`,
        },
        body,
        // A redirect would send a signed body somewhere the owner did not configure.
        redirect: "manual",
        signal: AbortSignal.timeout(ATTEMPT_TIMEOUT_MS),
      })
      await response.body?.cancel()
      if (response.status >= 200 && response.status < 300) return true
      outcome = `status ${response.status}`
      retry = retryable(response.status)
    } catch (e) {
      // The name only (TimeoutError, TypeError): the message can carry the URL.
      outcome = e instanceof Error ? e.name : "error"
    }
    if (!retry || attempt >= RETRY_WAITS_MS.length) {
      console.error(`release hook not delivered: ${label} attempts=${attempt + 1} last=${outcome}`)
      return false
    }
    await sleep(RETRY_WAITS_MS[attempt])
  }
}

/** Send a hook after the response. The runtime keeps the isolate alive for it where that is supported. */
export function sendReleaseHook(hook: ReleaseHook): void {
  const work = deliverReleaseHook(hook)
  try {
    const runtime = globalThis as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } }
    runtime.EdgeRuntime?.waitUntil?.(work)
  } catch {
    // Not in the edge runtime (tests, local): the promise simply runs.
  }
}

/** A version of a plugin was published on the stable channel without a candidate. */
export function sendPlainPublishHook(plugin: string, version: string, sha256: string): void {
  sendReleaseHook({ kind: "publish", plugin, version, sha256, hotfix: false })
}

/**
 * The provisioner's read signature: X-Boss-Timestamp (Unix seconds) and
 * X-Boss-Signature `v1=<hex HMAC(secret, "v1:<timestamp>:GET:<path and query after /plugin-store>")>`.
 * The text names the method and the route, so a hook's signature cannot be replayed as a read.
 */
export async function verifySignedRead(request: Request, now: number = Date.now()): Promise<boolean> {
  const secret = hookSecret()
  const timestamp = request.headers.get("X-Boss-Timestamp") ?? ""
  const signature = request.headers.get("X-Boss-Signature") ?? ""
  if (!secret || request.method !== "GET" || !/^\d{1,12}$/.test(timestamp)) return false
  if (Math.abs(now / 1000 - Number(timestamp)) > READ_WINDOW_SECONDS) return false
  const { pathname, search } = new URL(request.url)
  const path = pathname.replace(/^(\/functions\/v1)?\/plugin-store(?=\/)/, "") + search
  return constantTimeEquals(signature, `v1=${await hmacSha256Hex(secret, `v1:${timestamp}:GET:${path}`)}`)
}

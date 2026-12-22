import { assert, assertEquals } from "@std/assert"
import { deliverReleaseHook, hmacSha256Hex, type ReleaseHook, verifySignedRead } from "../utils/webhook.ts"

/**
 * The hook to the provisioner and the provisioner's signed reads. The two vectors are the shared ones every side of the
 * release-events and store contracts tests against, so a change here that still passes both cannot break the other end.
 */

const URL_ = "https://core.test/releases/hook"
const SECRET = "test-secret-0123456789-0123456789-ab"
const WITHDRAW: ReleaseHook = {
  kind: "withdraw",
  plugin: "ai.rever.boss.plugin.dynamic.max",
  version: "1.2.42",
  sha256: "a".repeat(64),
}

interface Sent {
  headers: Headers
  body: string
}

/** Run with the hook configured and `fetch` answering each attempt from `answers` (the last one repeats). */
async function withReceiver(
  answers: Array<number | Error>,
  fn: (sent: Sent[]) => Promise<void>,
  env: { url?: string; secret?: string } = { url: URL_, secret: SECRET },
) {
  const original = globalThis.fetch
  const sent: Sent[] = []
  globalThis.fetch = ((_url: string, init: RequestInit) => {
    const answer = answers[Math.min(sent.length, answers.length - 1)]
    sent.push({ headers: new Headers(init.headers), body: String(init.body) })
    return answer instanceof Error ? Promise.reject(answer) : Promise.resolve(new Response(null, { status: answer }))
  }) as typeof fetch
  if (env.url) Deno.env.set("PLUGIN_STORE_WEBHOOK_URL", env.url)
  if (env.secret) Deno.env.set("PLUGIN_STORE_WEBHOOK_SECRET", env.secret)
  try {
    await fn(sent)
  } finally {
    globalThis.fetch = original
    Deno.env.delete("PLUGIN_STORE_WEBHOOK_URL")
    Deno.env.delete("PLUGIN_STORE_WEBHOOK_SECRET")
  }
}

const noSleep = () => Promise.resolve()

Deno.test("hook: headers and body match the contract's shared vector", async () => {
  await withReceiver([202], async (sent) => {
    assert(await deliverReleaseHook(WITHDRAW, { now: () => 1798000000000 }))
    assertEquals(sent.length, 1)
    assertEquals(
      sent[0].body,
      `{"v":1,"kind":"withdraw","plugin":"ai.rever.boss.plugin.dynamic.max","version":"1.2.42","sha256":"${"a".repeat(64)}"}`,
    )
    assertEquals(sent[0].headers.get("X-Optimist-Timestamp"), "1798000000000")
    assertEquals(
      sent[0].headers.get("X-Optimist-Signature"),
      "sha256=e831c3b601be6457eeeb3d5902f02ef955aaca7fa926e2c8569cd706e07e1c13",
    )
  })
})

Deno.test("hook: a busy, broken or lagging receiver is retried with a fresh signature, then taken", async () => {
  await withReceiver([503, new TypeError("refused"), 409, 202], async (sent) => {
    const waits: number[] = []
    let clock = 1798000000000
    const taken = await deliverReleaseHook(WITHDRAW, {
      now: () => clock,
      sleep: (ms) => {
        waits.push(ms)
        clock += ms
        return Promise.resolve()
      },
    })
    assert(taken)
    assertEquals(waits, [1_000, 4_000, 10_000])
    assertEquals(new Set(sent.map((s) => s.headers.get("X-Optimist-Signature"))).size, 4)
    assertEquals(new Set(sent.map((s) => s.body)).size, 1)
  })
})

Deno.test("hook: gives up after four attempts, and at once on a refusal, without throwing", async () => {
  await withReceiver([500], async (sent) => {
    assertEquals(await deliverReleaseHook(WITHDRAW, { sleep: noSleep }), false)
    assertEquals(sent.length, 4)
  })
  for (const status of [400, 401, 404, 302]) {
    await withReceiver([status], async (sent) => {
      assertEquals(await deliverReleaseHook(WITHDRAW, { sleep: noSleep }), false)
      assertEquals(sent.length, 1, `status ${status}`)
    })
  }
})

Deno.test("hook: nothing is sent without both a URL and a real secret", async () => {
  for (const env of [{ url: URL_ }, { secret: SECRET }, { url: URL_, secret: "short" }]) {
    await withReceiver([202], async (sent) => {
      assertEquals(await deliverReleaseHook(WITHDRAW, { sleep: noSleep }), false)
      assertEquals(sent.length, 0)
    }, env)
  }
})

Deno.test("signed read: the contract's vector passes on every spelling of the route, and nothing else does", async () => {
  const secret = "test-secret-do-not-use"
  const path = "/candidate/00000000-0000-4000-8000-000000000002"
  const now = 1766400000_000
  const good = {
    "X-Boss-Timestamp": "1766400000",
    "X-Boss-Signature": "v1=dc325dc66e510725e0e524c66333578bf13c91633e84b73f7b3f9b8a7b0ccf3d",
  }
  const verify = (url: string, headers: Record<string, string>, method = "GET", at = now) =>
    verifySignedRead(new Request(`https://store.test${url}`, { method, headers }), at)

  assertEquals(await verify(path, good), false, "no secret configured")
  Deno.env.set("PLUGIN_STORE_WEBHOOK_SECRET", secret)
  try {
    assert(await verify(path, good))
    assert(await verify(`/plugin-store${path}`, good))
    assert(await verify(`/functions/v1/plugin-store${path}`, good))

    assertEquals(await verify(`${path}?x=1`, good), false, "the query is signed")
    assertEquals(await verify(path.replace(/2$/, "3"), good), false, "another candidate")
    assertEquals(await verify(path, good, "POST"), false, "reads only")
    assertEquals(await verify(path, {}), false, "unsigned")
    assert(await verify(path, good, "GET", now + 299_000))
    assertEquals(await verify(path, good, "GET", now + 301_000), false, "too old")
    assertEquals(await verify(path, good, "GET", now - 301_000), false, "from the future")

    // A hook's signature over the same secret is not a read.
    const hook = await hmacSha256Hex(secret, `1766400000.${path}`)
    assertEquals(await verify(path, { ...good, "X-Boss-Signature": `v1=${hook}` }), false)
  } finally {
    Deno.env.delete("PLUGIN_STORE_WEBHOOK_SECRET")
  }
})

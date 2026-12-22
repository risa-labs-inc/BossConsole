import { createRoute, type z } from "@hono/zod-openapi"
import type { SupabaseClient } from "@supabase/supabase-js"
import {
  CandidateErrorSchema,
  CandidateIdParamSchema,
  CandidateListResponseSchema,
  CandidateResponseSchema,
  type CandidateSchema,
  CandidateStateResponseSchema,
  CreateCandidateRequestSchema,
  ListCandidatesQuerySchema,
  PromoteCandidateRequestSchema,
  WithdrawCandidateRequestSchema
} from "../types/schemas.ts"
import {
  candidateManifest,
  type CandidateErrorCode,
  type CandidateRow,
  createCandidate,
  getCandidate,
  listCandidates,
  markCandidateReady,
  promoteCandidate,
  withdrawCandidate
} from "../services/candidates.ts"
import { computeRemoteSha256, extractManifestFromRemoteJar } from "../services/github.ts"
import { MAX_APP_IN_PLUGIN_CODE, MAX_APP_IN_PLUGIN_ERROR } from "../services/max-app.ts"
import { getPluginById, getPluginForPublish, getPluginOrgId } from "../services/plugins.ts"
import { authorizeVersionPublish } from "../services/publish-authz.ts"
import { deleteJar, getSignedDownloadUrl, getSignedUploadUrl } from "../services/storage.ts"
import { deleteStalePendingVersion, signVersion } from "../services/versions.ts"
import { type AuthResult, getAuthenticatedUser, logApiKeyAction } from "../utils/auth.ts"
import { registerDefinedPermissions, validateDeclaredPermissions } from "../utils/permissions.ts"
import { newRouter } from "../utils/router.ts"
import { sendReleaseHook, verifySignedRead } from "../utils/webhook.ts"

/**
 * Release candidates: CI uploads the jar while its tests run, consumers that hold the id prepare for it, and CI then
 * promotes or withdraws it. A candidate is never a version, so no catalogue or download route can return one.
 *
 * CI calls with an API key that has the publish scope and may publish the plugin. The two reads also take the
 * provisioner's HMAC signature (utils/webhook.ts). Every call is safe to repeat.
 */
const candidate = newRouter()

/** What the shared helpers need of a handler's context; each route's own type satisfies it. */
type Ctx = { req: { header(name: string): string | undefined } }
type ErrorStatus = 400 | 401 | 403 | 404 | 409 | 500 | 502
type Refusal = { status: ErrorStatus; error: string; code?: string }

const MESSAGES: Record<CandidateErrorCode, string> = {
  plugin_not_found: 'Plugin not found. Candidates are for plugins that already exist.',
  version_exists: 'That version is already published.',
  candidate_not_found: 'Candidate not found',
  candidate_withdrawn: 'The candidate was withdrawn. Create a new one.',
  candidate_expired: 'The candidate has expired. Create a new one.',
  candidate_not_ready: 'The candidate has not been verified yet. Upload the jar and call ready first.',
  sha256_mismatch: 'The sha256 does not match the candidate.',
  already_promoted: 'The candidate is already a published version and cannot be withdrawn.'
}

const refusal = (code: CandidateErrorCode): Refusal => ({
  status: code.endsWith('_not_found') ? 404 : 409,
  error: MESSAGES[code],
  code
})

const errorBody = (r: { error: string; code?: string }) => ({
  success: false as const,
  error: r.error,
  ...(r.code ? { code: r.code } : {})
})

const internalError = (what: string, e: unknown) => {
  console.error(`Error ${what} candidate:`, e)
  return errorBody({ error: 'Internal server error' })
}

const mergedAtMs = (c: CandidateRow) => c.merged_at ? { merged_at: Date.parse(c.merged_at) } : {}

/** Who is calling. Asked before any lookup, so an anonymous caller cannot probe ids. */
const authenticate = (ctx: Ctx, supabase: SupabaseClient) =>
  getAuthenticatedUser(supabase, ctx.req.header('Authorization'), ctx.req.header('X-API-Key'), {
    allowApiKey: true,
    requiredScopes: ['publish']
  })

/** May they publish a version of this plugin: the same rule as every other publish route. */
const mayPublish = async (
  supabase: SupabaseClient,
  user: AuthResult,
  plugin: { id: string; authorId: string | null },
  pluginId: string
) =>
  authorizeVersionPublish(
    supabase,
    user,
    plugin.authorId,
    await getPluginOrgId(supabase, plugin.id),
    'Not authorized to publish to this plugin. You are not the owner.',
    pluginId
  )

/** The candidate, its plugin and the caller, for every call that names a candidate. */
async function openCandidate(ctx: Ctx, supabase: SupabaseClient, id: string) {
  const auth = await authenticate(ctx, supabase)
  if (!auth.ok) return { ok: false as const, refusal: auth as Refusal }
  const found = await findCandidate(supabase, id)
  if (!found) return { ok: false as const, refusal: refusal('candidate_not_found') }
  const authz = await mayPublish(supabase, auth.user, found.plugin, found.plugin.pluginId)
  if (!authz.ok) return { ok: false as const, refusal: authz as Refusal }
  return { ok: true as const, row: found.row, pluginId: found.plugin.pluginId, user: auth.user }
}

async function findCandidate(supabase: SupabaseClient, id: string) {
  const row = await getCandidate(supabase, id)
  const plugin = row && await getPluginById(supabase, row.plugin_id)
  return row && plugin ? { row, plugin } : null
}

function present(c: CandidateRow, pluginId: string): z.infer<typeof CandidateSchema> {
  return {
    candidateId: c.id,
    pluginId,
    version: c.version,
    sha256: c.sha256,
    jarSize: c.jar_size,
    repo: c.repo,
    commit: c.commit_sha,
    state: c.state,
    createdAt: c.created_at,
    readyAt: c.ready_at,
    expiresAt: c.expires_at
  }
}

/** Jars nobody can fetch any more. A leftover costs storage and nothing else, so a failure is only logged. */
async function dropJars(supabase: SupabaseClient, paths: string[]) {
  for (const path of paths) {
    await deleteJar(supabase, path).catch((e) => console.error('Error deleting candidate jar:', e))
  }
}

const json = <T extends z.ZodTypeAny>(schema: T, description: string) => ({
  description,
  content: { 'application/json': { schema } }
})

const errors = {
  400: json(CandidateErrorSchema, 'Invalid request, or the jar is not what was announced'),
  401: json(CandidateErrorSchema, 'Authentication required'),
  403: json(CandidateErrorSchema, 'Caller may not publish this plugin'),
  404: json(CandidateErrorSchema, 'Plugin or candidate not found'),
  409: json(CandidateErrorSchema, 'The candidate or version is not in a state that allows this'),
  500: json(CandidateErrorSchema, 'Internal server error'),
  502: json(CandidateErrorSchema, 'The uploaded jar could not be read; retry')
}

// ============================================================================
// POST /candidate - create, or return the one for the same build
// ============================================================================

candidate.openapi(createRoute({
  method: 'post',
  path: '/candidate',
  tags: ['Candidates'],
  summary: 'Create a release candidate',
  request: { body: { content: { 'application/json': { schema: CreateCandidateRequestSchema } } } },
  responses: {
    200: json(CandidateStateResponseSchema, 'This build already has a candidate'),
    201: json(CandidateStateResponseSchema, 'Created; upload the jar to uploadUrl'),
    ...errors
  }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const body = ctx.req.valid('json')

    const auth = await authenticate(ctx, supabase)
    if (!auth.ok) return ctx.json(errorBody(auth), auth.status)
    const plugin = await getPluginForPublish(supabase, body.pluginId)
    if (!plugin) {
      const r = refusal('plugin_not_found')
      return ctx.json(errorBody(r), r.status)
    }
    const authz = await mayPublish(supabase, auth.user, plugin, body.pluginId)
    if (!authz.ok) return ctx.json(errorBody(authz), authz.status)
    if (plugin.kind === 'max-app') {
      return ctx.json(errorBody({
        code: 'max_app_unsupported',
        error: 'Max apps are reviewed before they are released and do not use candidates.'
      }), 400)
    }

    // A crashed publish can leave an unfinished row on the version's slot (#912).
    await deleteStalePendingVersion(supabase, plugin.id, body.version)
    const result = await createCandidate(supabase, plugin.id, body)
    await dropJars(supabase, result.removed)
    if (!result.ok) {
      const r = refusal(result.code)
      return ctx.json(errorBody(r), r.status)
    }
    const c = result.candidate
    if (auth.user.apiKeyId && result.changed) {
      await logApiKeyAction(supabase, auth.user.apiKeyId, 'candidate_create', body.pluginId, ctx.req.raw, true)
    }
    return ctx.json({
      success: true as const,
      candidateId: c.id,
      state: c.state,
      ...(c.state === 'uploading' ? { uploadUrl: await getSignedUploadUrl(supabase, c.jar_path) } : {})
    }, result.changed ? 201 : 200)
  } catch (e) {
    return ctx.json(internalError('creating', e), 500)
  }
})

// ============================================================================
// POST /candidate/{candidateId}/ready - verify the uploaded bytes
// ============================================================================

candidate.openapi(createRoute({
  method: 'post',
  path: '/candidate/{candidateId}/ready',
  tags: ['Candidates'],
  summary: 'Verify the uploaded jar and make the candidate available',
  request: { params: CandidateIdParamSchema },
  responses: { 200: json(CandidateStateResponseSchema, 'Verified'), ...errors }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const opened = await openCandidate(ctx, supabase, ctx.req.valid('param').candidateId)
    if (!opened.ok) return ctx.json(errorBody(opened.refusal), opened.refusal.status)
    const { row, pluginId, user } = opened

    const done = (c: CandidateRow) => ctx.json({
      success: true as const,
      candidateId: c.id,
      state: c.state,
      sha256: c.sha256,
      expiresAt: c.expires_at
    }, 200)
    if (row.state === 'ready' || row.state === 'promoted') return done(row)
    if (row.state === 'withdrawn') {
      const r = refusal('candidate_withdrawn')
      return ctx.json(errorBody(r), r.status)
    }

    const jarUrl = await getSignedDownloadUrl(supabase, row.jar_path, 3600, { serverSide: true })
    let hashed: Awaited<ReturnType<typeof computeRemoteSha256>>
    let read: Awaited<ReturnType<typeof extractManifestFromRemoteJar>>
    try {
      hashed = await computeRemoteSha256(jarUrl)
      // The upload URL cannot overwrite, so wrong bytes have to go or this candidate could never be completed.
      if (hashed.sha256 !== row.sha256) {
        await dropJars(supabase, [row.jar_path])
        return ctx.json(errorBody({
          code: 'sha256_mismatch',
          error: `The uploaded jar hashes to ${hashed.sha256}, not ${row.sha256}. Upload it again.`
        }), 400)
      }
      read = await extractManifestFromRemoteJar(jarUrl)
    } catch (e) {
      console.error('Error reading candidate jar:', e)
      return ctx.json(errorBody({ code: 'jar_unreadable', error: 'The uploaded jar could not be read' }), 502)
    }

    if (read.manifest.pluginId !== pluginId || read.manifest.version !== row.version) {
      return ctx.json(errorBody({
        code: 'manifest_mismatch',
        error: `The jar declares ${read.manifest.pluginId}@${read.manifest.version}, the candidate is ${pluginId}@${row.version}.`
      }), 400)
    }
    if (read.maxAppEntry) {
      return ctx.json(errorBody({ code: MAX_APP_IN_PLUGIN_CODE, error: MAX_APP_IN_PLUGIN_ERROR }), 400)
    }
    const permissions = await validateDeclaredPermissions(supabase, read.manifest)
    if (!permissions.ok) {
      return ctx.json(errorBody({ code: 'permissions_undefined', error: permissions.error }), 400)
    }

    const result = await markCandidateReady(
      supabase, row.id, hashed.sha256, hashed.totalBytes, candidateManifest(read.manifest))
    if (!result.ok) {
      const r = refusal(result.code)
      return ctx.json(errorBody(r), r.status)
    }
    const c = result.candidate
    if (result.changed) {
      if (user.apiKeyId) {
        await logApiKeyAction(supabase, user.apiKeyId, 'candidate_ready', pluginId, ctx.req.raw, true)
      }
      sendReleaseHook({
        kind: 'candidate',
        plugin: pluginId,
        version: c.version,
        sha256: c.sha256,
        download_url: await getSignedDownloadUrl(supabase, c.jar_path),
        merge_sha: c.commit_sha,
        ...mergedAtMs(c)
      })
    }
    return done(c)
  } catch (e) {
    return ctx.json(internalError('verifying', e), 500)
  }
})

// ============================================================================
// POST /candidate/{candidateId}/promote - publish exactly these bytes
// ============================================================================

candidate.openapi(createRoute({
  method: 'post',
  path: '/candidate/{candidateId}/promote',
  tags: ['Candidates'],
  summary: 'Publish the candidate as a stable version',
  request: {
    params: CandidateIdParamSchema,
    body: { content: { 'application/json': { schema: PromoteCandidateRequestSchema } } }
  },
  responses: { 200: json(CandidateStateResponseSchema, 'Published'), ...errors }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const body = ctx.req.valid('json')
    const opened = await openCandidate(ctx, supabase, ctx.req.valid('param').candidateId)
    if (!opened.ok) return ctx.json(errorBody(opened.refusal), opened.refusal.status)
    const { row, pluginId, user } = opened

    // Signed only here: a withdrawn jar must never carry the store's signature. The SQL re-checks state under a lock.
    const promotable = row.state === 'ready' && row.sha256 === body.sha256
    if (promotable) await deleteStalePendingVersion(supabase, row.plugin_id, row.version)
    const signature = promotable ? await signVersion(row.id, pluginId, row.version, row.sha256) : null

    const result = await promoteCandidate(supabase, row.id, body.sha256, signature, body.changelog)
    if (!result.ok) {
      const r = refusal(result.code)
      return ctx.json(errorBody(r), r.status)
    }
    const c = result.candidate
    if (result.changed) {
      if (user.apiKeyId) {
        await logApiKeyAction(supabase, user.apiKeyId, 'candidate_promote', pluginId, ctx.req.raw, true)
      }
      // Auto-register the permissions this plugin introduces (ungranted; an admin grants them later).
      if (c.manifest) await registerDefinedPermissions(supabase, { ...c.manifest, pluginId })
      sendReleaseHook({
        kind: 'publish',
        plugin: pluginId,
        version: c.version,
        sha256: c.sha256,
        merge_sha: c.commit_sha,
        ...mergedAtMs(c),
        hotfix: false
      })
    }
    return ctx.json({
      success: true as const,
      candidateId: c.id,
      state: c.state,
      versionId: c.version_id,
      version: c.version,
      sha256: c.sha256
    }, 200)
  } catch (e) {
    return ctx.json(internalError('promoting', e), 500)
  }
})

// ============================================================================
// POST /candidate/{candidateId}/withdraw
// ============================================================================

candidate.openapi(createRoute({
  method: 'post',
  path: '/candidate/{candidateId}/withdraw',
  tags: ['Candidates'],
  summary: 'Withdraw a candidate that will not be released',
  request: {
    params: CandidateIdParamSchema,
    body: { content: { 'application/json': { schema: WithdrawCandidateRequestSchema } } }
  },
  responses: { 200: json(CandidateStateResponseSchema, 'Withdrawn'), ...errors }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const opened = await openCandidate(ctx, supabase, ctx.req.valid('param').candidateId)
    if (!opened.ok) return ctx.json(errorBody(opened.refusal), opened.refusal.status)
    const { row, pluginId, user } = opened

    const result = await withdrawCandidate(supabase, row.id, ctx.req.valid('json').reason)
    if (!result.ok) {
      const r = refusal(result.code)
      return ctx.json(errorBody(r), r.status)
    }
    const c = result.candidate
    if (result.changed) {
      if (user.apiKeyId) {
        await logApiKeyAction(supabase, user.apiKeyId, 'candidate_withdraw', pluginId, ctx.req.raw, true)
      }
      // Nobody was told about one that never became ready.
      if (result.wasReady) {
        sendReleaseHook({ kind: 'withdraw', plugin: pluginId, version: c.version, sha256: c.sha256 })
      }
      await dropJars(supabase, [c.jar_path])
    }
    return ctx.json({ success: true as const, candidateId: c.id, state: c.state }, 200)
  } catch (e) {
    return ctx.json(internalError('withdrawing', e), 500)
  }
})

// ============================================================================
// GET /candidate and GET /candidate/{candidateId}
// ============================================================================

candidate.openapi(createRoute({
  method: 'get',
  path: '/candidate',
  tags: ['Candidates'],
  summary: "List a plugin's candidates in one state, newest first",
  request: { query: ListCandidatesQuerySchema },
  responses: { 200: json(CandidateListResponseSchema, 'At most 20'), ...errors }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const { pluginId, state } = ctx.req.valid('query')
    // The provisioner signs its reads; anyone else is a publisher.
    const auth = await verifySignedRead(ctx.req.raw) ? null : await authenticate(ctx, supabase)
    if (auth && !auth.ok) return ctx.json(errorBody(auth), auth.status)
    const plugin = await getPluginForPublish(supabase, pluginId)
    if (!plugin) {
      const r = refusal('plugin_not_found')
      return ctx.json(errorBody(r), r.status)
    }
    if (auth) {
      const authz = await mayPublish(supabase, auth.user, plugin, pluginId)
      if (!authz.ok) return ctx.json(errorBody(authz), authz.status)
    }
    const rows = await listCandidates(supabase, plugin.id, state)
    return ctx.json({ success: true as const, candidates: rows.map((c) => present(c, pluginId)) }, 200)
  } catch (e) {
    return ctx.json(internalError('listing', e), 500)
  }
})

candidate.openapi(createRoute({
  method: 'get',
  path: '/candidate/{candidateId}',
  tags: ['Candidates'],
  summary: 'Read one candidate, with a download URL while it is ready or promoted',
  request: { params: CandidateIdParamSchema },
  responses: { 200: json(CandidateResponseSchema, 'The candidate'), ...errors }
}), async (ctx) => {
  try {
    const supabase = ctx.get('supabase')
    const { candidateId } = ctx.req.valid('param')
    let row: CandidateRow
    let pluginId: string
    if (await verifySignedRead(ctx.req.raw)) {
      const found = await findCandidate(supabase, candidateId)
      if (!found) {
        const r = refusal('candidate_not_found')
        return ctx.json(errorBody(r), r.status)
      }
      row = found.row
      pluginId = found.plugin.pluginId
    } else {
      const opened = await openCandidate(ctx, supabase, candidateId)
      if (!opened.ok) return ctx.json(errorBody(opened.refusal), opened.refusal.status)
      row = opened.row
      pluginId = opened.pluginId
    }
    const available = row.state === 'ready' || row.state === 'promoted'
    return ctx.json({
      success: true as const,
      candidate: {
        ...present(row, pluginId),
        ...(available ? { downloadUrl: await getSignedDownloadUrl(supabase, row.jar_path) } : {})
      }
    }, 200)
  } catch (e) {
    return ctx.json(internalError('reading', e), 500)
  }
})

export default candidate

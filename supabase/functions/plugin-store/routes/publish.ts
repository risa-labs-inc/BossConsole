import { createRoute, z } from "@hono/zod-openapi"
import {
  PublishPluginRequestSchema,
  PublishPluginResponseSchema,
  PublishVersionRequestSchema,
  PublishVersionResponseSchema,
  FinalizeVersionRequestSchema,
  FinalizeVersionResponseSchema,
  PublishFromGitHubRequestSchema,
  PublishFromGitHubResponseSchema,
  PublishFromGitHubMetadataRequestSchema,
  PublishFromGitHubMetadataResponseSchema,
  ErrorResponseSchema
} from "../types/schemas.ts"
import { getPluginForPublish, createPlugin, setPluginTags, getPluginById, getPluginOrgId, updatePlugin } from "../services/plugins.ts"
import {
  authorizeVersionPublish,
  authorizeNewPluginPublish,
  preflightPublishAuthz,
} from "../services/publish-authz.ts"
import {
  createVersion,
  versionExists,
  finalizeVersion,
  finalizeVersionForReview,
  getVersionById,
  deleteStalePendingVersion,
} from "../services/versions.ts"
import {
  checkMaxAppJar,
  fetchJarBytes,
  MaxAppJarError,
  sha256Hex,
  maxAppEntryInZip,
  MAX_APP_IN_PLUGIN_CODE,
  MAX_APP_IN_PLUGIN_ERROR
} from "../services/max-app.ts"
import { getSignedUploadUrl, getSignedDownloadUrl, generateJarPath, uploadJar } from "../services/storage.ts"
import { getAuthenticatedUser, getUserDisplayName, logApiKeyAction } from "../utils/auth.ts"
import {
  fetchPluginFromGitHub,
  parseGitHubUrl,
  fetchLatestRelease,
  fetchRepoIsPrivate,
  findJarAsset,
  extractManifestFromRemoteJar,
  computeRemoteSha256,
  isAllowedExternalJarUrl,
  JarTooLargeError,
} from "../services/github.ts"
import {
  registerDefinedPermissions,
  validateDeclaredPermissions,
} from "../utils/permissions.ts"
import { newRouter } from "../utils/router.ts"
import { sendPlainPublishHook } from "../utils/webhook.ts"

const publish = newRouter()

// ============================================================================
// POST /publish - Publish a new plugin
// ============================================================================

const publishPluginRoute = createRoute({
  method: 'post',
  path: '/publish',
  tags: ['Publish'],
  summary: 'Publish a new plugin',
  description: 'Create a new plugin entry in the store. Requires authentication.',
  request: {
    body: {
      content: {
        'application/json': {
          schema: PublishPluginRequestSchema
        }
      }
    }
  },
  responses: {
    201: {
      description: 'Plugin published successfully',
      content: {
        'application/json': {
          schema: PublishPluginResponseSchema
        }
      }
    },
    400: {
      description: 'Invalid request or plugin ID already exists',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    401: {
      description: 'Authentication required',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    403: {
      description: 'Caller may not publish: no plugins.create permission and no organisation they '
        + 'may publish for, or the API key lacks the publish scope',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    500: {
      description: 'Internal server error',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    }
  }
})

publish.openapi(publishPluginRoute, async (ctx) => {
  try {
    const supabase = ctx.get("supabase")
    const body = ctx.req.valid('json')

    // Verify authentication (JWT or API key with 'publish' scope)
    const authHeader = ctx.req.header('Authorization')
    const apiKeyHeader = ctx.req.header('X-API-Key')
    const auth = await getAuthenticatedUser(supabase, authHeader, apiKeyHeader, {
      allowApiKey: true,
      requiredScopes: ['publish'],
    })

    if (!auth.ok) {
      return ctx.json({ success: false, error: auth.error }, auth.status)
    }
    const user = auth.user

    // May they publish at all, and for whom. One call because the two halves are not separable:
    // the org-scoped path exists precisely because "may you publish" cannot be answered without
    // knowing where the plugin would land. Authorised BEFORE any row is written - this handler runs
    // as service role, so the `can_publish_org_plugin` WITH CHECK on `plugins` is bypassed and
    // nothing else would refuse an organisation the caller has no rights in.
    const authz = await authorizeNewPluginPublish(supabase, user, body.orgId, body.pluginId)
    if (!authz.ok) {
      return ctx.json({ success: false, error: authz.error }, authz.status)
    }

    // Reject dangling required permissions before creating any rows.
    const permCheck = await validateDeclaredPermissions(supabase, body)
    if (!permCheck.ok) {
      return ctx.json({ success: false, error: permCheck.error }, 400)
    }

    // Check if plugin ID already exists. Must see unpublished rows too: they still hold the
    // unique plugin_id index, so missing one here turns a clean 400 into a 23505 on insert.
    const existing = await getPluginForPublish(supabase, body.pluginId)
    if (existing) {
      return ctx.json({ success: false, error: 'Plugin ID already exists' }, 400)
    }

    // The display name is ALWAYS derived from the authenticated user. A
    // publisher-supplied authorName is free text rendered as "Published by
    // ..." and returned in store JSON, so honouring it let any publisher
    // claim "BOSS Team" or an org they do not belong to. The field stays in
    // the request schema for compatibility but is ignored.
    const authorName = await getUserDisplayName(supabase, user.userId)

    // Create plugin
    const result = await createPlugin(
      supabase,
      user.userId,
      authorName,
      body.pluginId,
      body.displayName,
      body.description,
      body.homepageUrl,
      body.iconUrl,
      body.type,
      body.apiVersion,
      body.requiredPermissions,
      authz.orgId,
      // An organisation publishing for itself lands on its own shelf. A `plugins.create` publish
      // keeps the column default ('public'), which is what every existing publisher gets.
      authz.orgScoped ? 'org' : null,
      // Set once, here. Nothing updates it afterwards: a reviewed Max app turned into a 'plugin'
      // would publish its next versions without review.
      body.kind
    )

    // Auto-register the permissions this plugin introduces (ungranted; admin grants later).
    await registerDefinedPermissions(supabase, body)

    // Set tags
    if (body.tags.length > 0) {
      await setPluginTags(supabase, result.id, body.tags)
    }

    // Log API key usage if applicable
    if (user.apiKeyId) {
      await logApiKeyAction(
        supabase,
        user.apiKeyId,
        'publish',
        body.pluginId,
        ctx.req.raw,
        true
      )
    }

    return ctx.json({
      success: true,
      id: result.id,
      pluginId: body.pluginId
    }, 201)
  } catch (error) {
    console.error('Error publishing plugin:', error)
    return ctx.json({ 
      success: false, 
      error: 'Internal server error'
    }, 500)
  }
})

// ============================================================================
// POST /:pluginId/version - Publish a new version
// ============================================================================

const publishVersionRoute = createRoute({
  method: 'post',
  path: '/{pluginId}/version',
  tags: ['Publish'],
  summary: 'Publish a new version',
  description: 'Create a new version for an existing plugin. Returns an upload URL for the JAR file. Requires authentication.',
  request: {
    params: z.object({
      pluginId: z.string()
    }),
    body: {
      content: {
        'application/json': {
          schema: PublishVersionRequestSchema
        }
      }
    }
  },
  responses: {
    201: {
      description: 'Version created successfully, use uploadUrl to upload JAR',
      content: {
        'application/json': {
          schema: PublishVersionResponseSchema
        }
      }
    },
    400: {
      description: 'Invalid request or version already exists',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    401: {
      description: 'Authentication required',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    403: {
      description: 'Not authorized to publish to this plugin',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    404: {
      description: 'Plugin not found',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    500: {
      description: 'Internal server error',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    }
  }
})

publish.openapi(publishVersionRoute, async (ctx) => {
  try {
    const supabase = ctx.get("supabase")
    const { pluginId } = ctx.req.valid('param')
    const body = ctx.req.valid('json')

    // Verify authentication (JWT or API key with 'version' scope)
    const authHeader = ctx.req.header('Authorization')
    const apiKeyHeader = ctx.req.header('X-API-Key')
    const auth = await getAuthenticatedUser(supabase, authHeader, apiKeyHeader, {
      allowApiKey: true,
      requiredScopes: ['version'],
    })

    if (!auth.ok) {
      return ctx.json({ success: false, error: auth.error }, auth.status)
    }
    const user = auth.user

    // Get plugin, unpublished rows included: gating on the storefront's published filter here
    // made an unpublished plugin look absent and 404 its owner's version publishes.
    const plugin = await getPluginForPublish(supabase, pluginId)
    if (!plugin) {
      return ctx.json({ success: false, error: 'Plugin not found' }, 404)
    }

    // May they publish a version of THIS plugin. Gated on the organisation the plugin is already
    // recorded against, never a fresh resolution: ownership is a property of the plugin, so
    // re-deriving here would let a membership change move somebody else's work.
    const authz = await authorizeVersionPublish(
      supabase,
      user,
      plugin.authorId,
      await getPluginOrgId(supabase, plugin.id),
      'Not authorized to publish to this plugin',
      pluginId
    )
    if (!authz.ok) {
      return ctx.json({ success: false, error: authz.error }, authz.status)
    }

    // Check if version already exists. One legitimate way for that to happen is
    // a publish that died between createVersion and its finalize (client
    // crash, dropped upload): that row is unfinalized — never "latest", never
    // downloadable — but it still squats on the UNIQUE(plugin_id, version)
    // slot. Reap it if its upload window has lapsed so the retry can proceed;
    // anything else is a real collision (#912).
    if (await versionExists(supabase, plugin.id, body.version)) {
      const reaped = await deleteStalePendingVersion(supabase, plugin.id, body.version)
        .catch((e) => {
          console.error('Error reaping stale pending version:', e)
          return false
        })
      if (!reaped) {
        return ctx.json({ success: false, error: 'Version already exists' }, 400)
      }
    }

    // Generate JAR path
    const jarPath = generateJarPath(pluginId, body.version)

    // Create version record
    const result = await createVersion(
      supabase,
      plugin.id,
      body.version,
      body.changelog,
      body.minBossVersion,
      body.minIpcVersion,
      body.dependencies,
      jarPath,
      body.minApiVersion,
      {
        channel: body.channel,
        // A Max app version waits for review from its first moment: the column default would approve it.
        ...(plugin.kind === 'max-app' ? { reviewStatus: 'pending_review' as const } : {})
      }
    )

    // Generate upload URL
    const uploadUrl = await getSignedUploadUrl(supabase, jarPath)

    // Refresh the install gate to this version's manifest value ("latest wins").
    // Only when explicitly provided — absent leaves the existing gate untouched.
    if (body.requiredPermissions !== undefined) {
      await updatePlugin(supabase, plugin.id, { requiredPermissions: body.requiredPermissions })
    }

    // Log API key usage if applicable
    if (user.apiKeyId) {
      await logApiKeyAction(
        supabase,
        user.apiKeyId,
        'version',
        pluginId,
        ctx.req.raw,
        true
      )
    }

    return ctx.json({
      success: true,
      versionId: result.id,
      uploadUrl
    }, 201)
  } catch (error) {
    console.error('Error publishing version:', error)
    return ctx.json({ 
      success: false, 
      error: 'Internal server error'
    }, 500)
  }
})

// ============================================================================
// POST /version/finalize - Finalize version after JAR upload
// ============================================================================

const finalizeVersionRoute = createRoute({
  method: 'post',
  path: '/version/finalize',
  tags: ['Publish'],
  summary: 'Finalize version after JAR upload',
  description: 'Update version metadata after JAR has been uploaded. Requires authentication. For a Max app '
    + '(kind max-app) the JAR must be content-only (META-INF/max-app/ files and one inert stub class); the version '
    + 'then waits for review, unsigned, and is signed when a reviewer approves it.',
  request: {
    body: {
      content: {
        'application/json': {
          schema: FinalizeVersionRequestSchema
        }
      }
    }
  },
  responses: {
    200: {
      description: 'Version finalized successfully',
      content: {
        'application/json': {
          schema: FinalizeVersionResponseSchema
        }
      }
    },
    400: {
      description: 'Invalid request',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    401: {
      description: 'Authentication required',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    403: {
      description: 'Not authorized',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    404: {
      description: 'Version not found',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    500: {
      description: 'Internal server error',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    409: {
      description: 'Max app only: the version was already reviewed, or the JAR changed during the check',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    502: {
      description: 'Failed to fetch or hash the uploaded JAR',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    }
  }
})

publish.openapi(finalizeVersionRoute, async (ctx) => {
  try {
    const supabase = ctx.get("supabase")
    const body = ctx.req.valid('json')

    // Verify authentication (JWT or API key with 'finalize' scope)
    const authHeader = ctx.req.header('Authorization')
    const apiKeyHeader = ctx.req.header('X-API-Key')
    const auth = await getAuthenticatedUser(supabase, authHeader, apiKeyHeader, {
      allowApiKey: true,
      requiredScopes: ['finalize'],
    })

    if (!auth.ok) {
      return ctx.json({ success: false, error: auth.error }, auth.status)
    }
    const user = auth.user

    // Get version
    const version = await getVersionById(supabase, body.versionId)
    if (!version) {
      return ctx.json({ success: false, error: 'Version not found' }, 404)
    }

    // Get plugin to verify ownership
    const plugin = await getPluginById(supabase, version.pluginId)
    if (!plugin) {
      return ctx.json({ success: false, error: 'Plugin not found' }, 404)
    }

    // May they publish a version of THIS plugin. Gated on the organisation the plugin is already
    // recorded against, never a fresh resolution: ownership is a property of the plugin, so
    // re-deriving here would let a membership change move somebody else's work.
    const authz = await authorizeVersionPublish(
      supabase,
      user,
      plugin.authorId,
      await getPluginOrgId(supabase, plugin.id),
      'Not authorized',
      plugin.pluginId
    )
    if (!authz.ok) {
      return ctx.json({ success: false, error: authz.error }, authz.status)
    }

    // Recompute the hash server-side — the store signature must anchor to
    // bytes the server observed, never a client claim. The client-supplied
    // sha256 stays as a sanity check, mirroring the GitHub publish path.
    //
    // Cost: this re-streams the just-uploaded JAR from storage once per
    // publish (memory-flat, capped by MAX_HASHABLE_BYTES=500MB in
    // computeRemoteSha256). Same-region storage streams run well inside the
    // function's wall-clock budget for real plugin sizes (~1-100MB); storage
    // exposes no trustworthy precomputed sha256 to use instead (object
    // eTags are md5/multipart-composite).
    const isExternal = version.jarPath.startsWith('https://')
    if (isExternal && !isAllowedExternalJarUrl(version.jarPath)) {
      return ctx.json({ success: false, error: 'External JAR URL host not allowed' }, 400)
    }
    const jarUrl = isExternal
      ? version.jarPath
      : await getSignedDownloadUrl(supabase, version.jarPath, 3600, { serverSide: true })

    let computedSha256: string
    let observedBytes: number
    const hashStartMs = Date.now()
    try {
      const hashed = await computeRemoteSha256(jarUrl)
      computedSha256 = hashed.sha256
      observedBytes = hashed.totalBytes
    } catch (e) {
      console.error(`finalize hash recompute FAILED after ${Date.now() - hashStartMs}ms: version=${body.versionId}`)
      return ctx.json({
        success: false,
        error: `Failed to compute JAR hash: ${(e as Error).message}`
      }, 502)
    }
    // Telemetry for the re-stream cost: finalize latency scales with JAR
    // size (capped at MAX_HASHABLE_BYTES) — watch these lines in prod to see
    // whether large plugins push toward the function's wall-clock budget.
    console.log(
      `finalize hash recompute: version=${body.versionId} bytes=${observedBytes} ms=${Date.now() - hashStartMs}`,
    )

    if (body.sha256.toLowerCase() !== computedSha256) {
      return ctx.json({
        success: false,
        error: `SHA-256 mismatch: client reported ${body.sha256.toLowerCase()}, server computed ${computedSha256}. The uploaded JAR may not match what you built locally.`
      }, 400)
    }

    // The signature anchor is pluginId|version|sha256. Download-time
    // verification uses the store row's version; load-time re-derives the
    // anchor from the JAR's manifest version. Those must match verbatim or a
    // valid sidecar fails at load. This two-step upload path takes the version
    // from the client's body.version, so assert it equals the JAR's manifest
    // identity here — a mismatch is rejected at publish, never surfaced as a
    // spurious "tampered" rejection on users' machines. (The GitHub publish
    // path already derives the version straight from the manifest.)
    try {
      const { manifest: jarManifest, maxAppEntry } = await extractManifestFromRemoteJar(jarUrl)
      if (jarManifest.pluginId !== plugin.pluginId || jarManifest.version !== version.version) {
        return ctx.json({
          success: false,
          error: `Manifest identity mismatch: JAR declares ${jarManifest.pluginId}@${jarManifest.version} but the version row is ${plugin.pluginId}@${version.version}. The stored version string must match the manifest verbatim.`
        }, 400)
      }
      // A plain plugin must not carry a Max app: it would reach Max's App drawer signed, without the check or review.
      if (plugin.kind !== 'max-app' && maxAppEntry) {
        console.log(`finalize refused: version=${body.versionId} code=${MAX_APP_IN_PLUGIN_CODE}`)
        return ctx.json({ success: false, code: MAX_APP_IN_PLUGIN_CODE, error: MAX_APP_IN_PLUGIN_ERROR }, 400)
      }
    } catch (e) {
      return ctx.json({
        success: false,
        error: `Failed to read JAR manifest for identity check: ${(e as Error).message}`
      }, 502)
    }

    // A Max app: the content-only check on the bytes just hashed, then pending_review and UNSIGNED. It is signed only
    // when a plugins.review holder approves it (routes/admin.ts). A plugin keeps today's path exactly: signed, approved.
    if (plugin.kind === 'max-app') {
      // A version already decided (approved or rejected) is never re-opened by re-finalizing it: publish a new one.
      if ((version.reviewStatus ?? 'approved') !== 'pending_review') {
        return ctx.json({
          success: false,
          code: 'max_app_already_reviewed',
          error: 'This Max app version has already been reviewed. Publish a new version instead.'
        }, 409)
      }
      let reviewMeta: Record<string, unknown>
      try {
        const bytes = await fetchJarBytes(jarUrl)
        // The check must judge the very bytes that were hashed (and that the reviewer will approve and sign).
        if (await sha256Hex(bytes) !== computedSha256) {
          return ctx.json({
            success: false,
            code: 'max_app_jar_changed',
            error: 'The JAR changed while it was being checked. Upload it again and finalize.'
          }, 409)
        }
        reviewMeta = { ...await checkMaxAppJar(bytes, { pluginId: plugin.pluginId, version: version.version }) }
      } catch (e) {
        if (e instanceof MaxAppJarError) {
          console.log(`finalize max-app refused: version=${body.versionId} code=${e.code}`)
          return ctx.json({ success: false, code: e.code, error: e.message }, 400)
        }
        return ctx.json({
          success: false,
          error: `Failed to read the JAR for the Max app check: ${(e as Error).message}`
        }, 502)
      }
      await finalizeVersionForReview(supabase, body.versionId, computedSha256, observedBytes, reviewMeta)
      if (user.apiKeyId) {
        await logApiKeyAction(supabase, user.apiKeyId, 'finalize', plugin.pluginId, ctx.req.raw, true)
      }
      return ctx.json({ success: true, reviewStatus: 'pending_review' as const }, 200)
    }

    // Finalize version
    await finalizeVersion(supabase, body.versionId, computedSha256, observedBytes, plugin.pluginId, version.version)
    // Only stable is a release; beta and test never become latest.
    if ((version.channel ?? 'stable') === 'stable') {
      sendPlainPublishHook(plugin.pluginId, version.version, computedSha256)
    }

    // Log API key usage if applicable
    if (user.apiKeyId) {
      await logApiKeyAction(
        supabase,
        user.apiKeyId,
        'finalize',
        plugin.pluginId, // Use the string pluginId from the looked-up plugin
        ctx.req.raw,
        true
      )
    }

    return ctx.json({ success: true }, 200)
  } catch (error) {
    console.error('Error finalizing version:', error)
    return ctx.json({ 
      success: false, 
      error: 'Internal server error'
    }, 500)
  }
})

// ============================================================================
// POST /github - Simplified publish from GitHub URL
// ============================================================================

const publishFromGitHubRoute = createRoute({
  method: 'post',
  path: '/github',
  tags: ['Publish'],
  summary: 'Publish plugin from GitHub release',
  description: 'Simplified endpoint that fetches a plugin JAR from GitHub releases, extracts metadata from plugin.json, and publishes in one step. Requires authentication.',
  request: {
    body: {
      content: {
        'application/json': {
          schema: PublishFromGitHubRequestSchema
        }
      }
    }
  },
  responses: {
    201: {
      description: 'Plugin published successfully',
      content: {
        'application/json': {
          schema: PublishFromGitHubResponseSchema
        }
      }
    },
    400: {
      description: 'Invalid request or GitHub URL',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    401: {
      description: 'Authentication required',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    403: {
      description: 'Not authorized to publish to this plugin',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    },
    500: {
      description: 'Internal server error',
      content: {
        'application/json': {
          schema: ErrorResponseSchema
        }
      }
    }
  }
})

publish.openapi(publishFromGitHubRoute, async (ctx) => {
  try {
    const supabase = ctx.get("supabase")
    const body = ctx.req.valid('json')

    // Verify authentication (JWT or API key with 'publish' scope)
    const authHeader = ctx.req.header('Authorization')
    const apiKeyHeader = ctx.req.header('X-API-Key')
    const auth = await getAuthenticatedUser(supabase, authHeader, apiKeyHeader, {
      allowApiKey: true,
      requiredScopes: ['publish'],
    })

    if (!auth.ok) {
      return ctx.json({ success: false, error: auth.error }, auth.status)
    }
    const user = auth.user

    // Refuse a caller with no publishing rights at all BEFORE the GitHub fetch below. The full
    // decision needs the manifest (it is what says whether the plugin already exists, and so which
    // organisation to authorise against), and the manifest costs a release download - which is not
    // work to do on behalf of somebody who cannot publish anything anywhere.
    const preflight = await preflightPublishAuthz(supabase, user)
    if (preflight) {
      return ctx.json({ success: false, error: preflight.error }, preflight.status)
    }

    // Fetch plugin from GitHub
    console.log(`Fetching plugin from GitHub: ${body.githubUrl}`)
    let githubResult: Awaited<ReturnType<typeof fetchPluginFromGitHub>>
    try {
      githubResult = await fetchPluginFromGitHub(body.githubUrl)
    } catch (e) {
      if (e instanceof JarTooLargeError) {
        return ctx.json({
          success: false,
          error: e.message
        }, 400)
      }
      throw e
    }
    const { manifest, jarData, jarSize, sha256, releaseNotes, version } = githubResult

    console.log(`Extracted manifest: ${manifest.pluginId} v${version}`)

    // Max apps never publish here (refused below for an existing one), so a jar carrying one is refused outright.
    if (maxAppEntryInZip(new Uint8Array(jarData))) {
      return ctx.json({ success: false, code: MAX_APP_IN_PLUGIN_CODE, error: MAX_APP_IN_PLUGIN_ERROR }, 400)
    }

    // Reject dangling required permissions before creating any rows.
    const permCheck = await validateDeclaredPermissions(supabase, manifest)
    if (!permCheck.ok) {
      return ctx.json({ success: false, error: permCheck.error }, 400)
    }

    // Check if plugin already exists, unpublished rows included - see getPluginForPublish.
    const existingPlugin = await getPluginForPublish(supabase, manifest.pluginId)
    let pluginUuid: string
    let isNewPlugin = false

    if (existingPlugin) {
      // May they publish a version of THIS plugin - gated on the organisation it is already
      // recorded against, not on a fresh resolution of the caller's memberships.
      const authz = await authorizeVersionPublish(
        supabase,
        user,
        existingPlugin.authorId,
        await getPluginOrgId(supabase, existingPlugin.id),
        'Not authorized to publish to this plugin. You are not the owner.',
        manifest.pluginId
      )
      if (!authz.ok) {
        return ctx.json({ success: false, error: authz.error }, authz.status)
      }

      // Max apps publish only through POST /{pluginId}/version and /version/finalize, where the jar is checked for
      // content-only and the version waits for review. This path would finalize and sign it on the spot.
      if (existingPlugin.kind === 'max-app') {
        return ctx.json({
          success: false,
          error: 'This plugin is a Max app. Publish its versions with POST /{pluginId}/version and /version/finalize, where they are checked and reviewed.'
        }, 400)
      }

      pluginUuid = existingPlugin.id

      // Publishing a version is an explicit request to be in the store, so an unpublished row is
      // restored here. Without this the lookup fix alone would return 200 while leaving the
      // plugin invisible, which is a worse failure than the 500 it replaced. Nothing in this
      // function ever sets published = false (admin delete is a hard delete), so this cannot be
      // undoing a moderation action taken through the product; it is logged so an out-of-band
      // unpublish is not silently reversed.
      if (!existingPlugin.published) {
        console.log(`Re-publishing previously unpublished plugin ${manifest.pluginId}`)
      }

      // Update plugin metadata from manifest
      await updatePlugin(supabase, pluginUuid, {
        displayName: manifest.displayName,
        description: manifest.description,
        homepageUrl: manifest.url || manifest.homepageUrl,
        iconUrl: manifest.iconUrl,
        type: (manifest.type as string || 'panel').toLowerCase(),
        apiVersion: manifest.apiVersion,
        requiredPermissions: manifest.requiredPermissions || [],
        published: true
      })
    } else {
      // Create new plugin
      isNewPlugin = true
      // manifest.author is publisher-controlled text from plugin.json - the
      // same impersonation vector as a request authorName - so the display
      // name is derived from the authenticated user, never the manifest.
      const authorName = await getUserDisplayName(supabase, user.userId)

      // Which organisation owns it, and whether they may publish for it at all. The preflight
      // above only established that they can publish SOMEWHERE.
      const authz = await authorizeNewPluginPublish(supabase, user, body.orgId, manifest.pluginId)
      if (!authz.ok) {
        return ctx.json({ success: false, error: authz.error }, authz.status)
      }

      const result = await createPlugin(
        supabase,
        user.userId,
        authorName,
        manifest.pluginId,
        manifest.displayName,
        manifest.description || '',
        manifest.url || manifest.homepageUrl || body.githubUrl, // Fall back to GitHub URL if no homepage
        manifest.iconUrl || '',
        ((manifest.type as string) || 'panel').toLowerCase(),
        manifest.apiVersion,
        manifest.requiredPermissions || [],
        authz.orgId,
        // An organisation publishing for itself lands on its own shelf, not the global one.
        authz.orgScoped ? 'org' : null
      )

      pluginUuid = result.id
    }

    // Set tags (from manifest or request body)
    const tags = body.tags?.length ? body.tags : (manifest.tags || [])
    if (tags.length > 0) {
      await setPluginTags(supabase, pluginUuid, tags)
    }

    // Check if version already exists. Same stale-pending reap as the two-step
    // path above (#912): this route also has a createVersion → finalize
    // window that a mid-request crash can strand.
    if (await versionExists(supabase, pluginUuid, version)) {
      const reaped = await deleteStalePendingVersion(supabase, pluginUuid, version)
        .catch((e) => {
          console.error('Error reaping stale pending version:', e)
          return false
        })
      if (!reaped) {
        return ctx.json({
          success: false,
          error: `Version ${version} already exists for ${manifest.pluginId}`
        }, 400)
      }
    }

    // Generate JAR path and upload
    const jarPath = generateJarPath(manifest.pluginId, version)
    console.log(`Uploading JAR to: ${jarPath}`)
    await uploadJar(supabase, jarPath, jarData)

    // Create version record
    const changelog = body.changelog || releaseNotes || ''
    const versionResult = await createVersion(
      supabase,
      pluginUuid,
      version,
      changelog,
      manifest.minBossVersion || '1.0.0',
      manifest.minIpcVersion || '1.0.0',
      manifest.dependencies || [],
      jarPath,
      manifest.minApiVersion || ''
    )

    // Finalize version with SHA256 and size. Sign the exact version string
    // stored on the row (destructured from the GitHub release) — that is what
    // the download route returns and the host verifies in the anchor.
    await finalizeVersion(supabase, versionResult.id, sha256, jarSize, manifest.pluginId, version)
    sendPlainPublishHook(manifest.pluginId, version, sha256)

    // Log API key usage if applicable
    if (user.apiKeyId) {
      await logApiKeyAction(
        supabase,
        user.apiKeyId,
        'publish',
        manifest.pluginId,
        ctx.req.raw,
        true
      )
    }

    console.log(`Successfully published ${manifest.pluginId} v${version}`)

    // Auto-register the permissions this plugin introduces (ungranted; admin grants later).
    await registerDefinedPermissions(supabase, manifest)

    return ctx.json({
      success: true,
      pluginId: manifest.pluginId,
      displayName: manifest.displayName,
      version: version,
      created: isNewPlugin
    }, 201)
  } catch (error) {
    console.error('Error publishing from GitHub:', error)
    return ctx.json({
      success: false,
      error: 'Internal server error'
    }, 500)
  }
})

// ============================================================================
// POST /github/metadata - Metadata-only publish from GitHub (for large JARs)
// ============================================================================

const publishFromGitHubMetadataRoute = createRoute({
  method: 'post',
  path: '/github/metadata',
  tags: ['Publish'],
  summary: 'Publish plugin metadata from GitHub release (no JAR upload)',
  description: 'Registers a plugin using a pre-extracted manifest and the GitHub release download URL. No JAR download by the server. Ideal for large JARs (>50 MB) that exceed edge function memory limits.',
  request: {
    body: {
      content: {
        'application/json': {
          schema: PublishFromGitHubMetadataRequestSchema
        }
      }
    }
  },
  responses: {
    201: {
      description: 'Plugin published successfully',
      content: {
        'application/json': {
          schema: PublishFromGitHubMetadataResponseSchema
        }
      }
    },
    400: {
      description: 'Invalid request or GitHub URL',
      content: { 'application/json': { schema: ErrorResponseSchema } }
    },
    401: {
      description: 'Authentication required',
      content: { 'application/json': { schema: ErrorResponseSchema } }
    },
    403: {
      description: 'Not authorized to publish to this plugin',
      content: { 'application/json': { schema: ErrorResponseSchema } }
    },
    502: {
      description: 'Failed to fetch or hash the JAR from GitHub',
      content: { 'application/json': { schema: ErrorResponseSchema } }
    },
    500: {
      description: 'Internal server error',
      content: { 'application/json': { schema: ErrorResponseSchema } }
    }
  }
})

publish.openapi(publishFromGitHubMetadataRoute, async (ctx) => {
  try {
    const supabase = ctx.get("supabase")
    const body = ctx.req.valid('json')

    // Verify authentication
    const authHeader = ctx.req.header('Authorization')
    const apiKeyHeader = ctx.req.header('X-API-Key')
    const auth = await getAuthenticatedUser(supabase, authHeader, apiKeyHeader, {
      allowApiKey: true,
      requiredScopes: ['publish'],
    })

    if (!auth.ok) {
      return ctx.json({ success: false, error: auth.error }, auth.status)
    }
    const user = auth.user

    // Refuse a caller with no publishing rights at all BEFORE the GitHub work below. The full
    // decision needs the manifest (it is what says whether the plugin already exists, and so which
    // organisation to authorise against), and reaching it costs several GitHub round trips plus a
    // remote hash - not work to do on behalf of somebody who cannot publish anything anywhere.
    const preflight = await preflightPublishAuthz(supabase, user)
    if (preflight) {
      return ctx.json({ success: false, error: preflight.error }, preflight.status)
    }

    // Resolve the GitHub download URL for the JAR
    const parsed = parseGitHubUrl(body.githubUrl)
    if (!parsed) {
      return ctx.json({ success: false, error: 'Invalid GitHub URL' }, 400)
    }

    // Reject private repos on the metadata path. Unlike POST /github (which
    // re-hosts the JAR in Supabase Storage), this path stores the GitHub
    // download URL as the client-facing jar_path and never buffers the bytes —
    // so a token-less client could not install a private-repo plugin, and the
    // server-side manifest/hash steps below fetch the unauthenticated CDN URL,
    // which 404s for a private repo. Large (>50 MB) private plugins are simply
    // not supported here; fail fast with an actionable message instead of the
    // later 404-shaped failure.
    let repoIsPrivate: boolean
    try {
      repoIsPrivate = await fetchRepoIsPrivate(parsed.owner, parsed.repo)
    } catch (e) {
      return ctx.json({
        success: false,
        error: `Could not determine repository visibility: ${(e as Error).message}`
      }, 502)
    }
    if (repoIsPrivate) {
      return ctx.json({
        success: false,
        error: `Private repositories are not supported on the metadata (large-JAR) publish path: ` +
          `it stores the GitHub download URL for direct client download, which requires a public repo. ` +
          `Make ${parsed.owner}/${parsed.repo} public, or keep the plugin under 50 MB so it can be published ` +
          `via POST /github (which re-hosts the JAR in the store).`
      }, 400)
    }

    const release = await fetchLatestRelease(parsed.owner, parsed.repo, parsed.tag)
    const jarAsset = findJarAsset(release)
    if (!jarAsset) {
      // Deliberately generic — don't echo the resolved tag back to the caller.
      return ctx.json({
        success: false,
        error: 'No JAR asset found in the requested GitHub release'
      }, 400)
    }

    // Defense-in-depth: the JAR URL we're about to store (and clients will
    // download from) must come from a known GitHub host.
    if (!isAllowedExternalJarUrl(jarAsset.browser_download_url)) {
      return ctx.json({
        success: false,
        error: `Release JAR URL is not from an allowed GitHub host: ${jarAsset.browser_download_url}`
      }, 400)
    }

    // Extract the manifest server-side from the actual JAR on GitHub using
    // range requests — this is the authoritative source of truth for pluginId,
    // version, type, etc. Trusting a client-provided manifest would let a
    // publish-scoped caller register a plugin under any pluginId.
    let manifest: Awaited<ReturnType<typeof extractManifestFromRemoteJar>>['manifest']
    let maxAppEntry: string | null = null
    try {
      const extracted = await extractManifestFromRemoteJar(jarAsset.browser_download_url)
      manifest = extracted.manifest
      maxAppEntry = extracted.maxAppEntry
    } catch (e) {
      return ctx.json({
        success: false,
        error: `Failed to extract manifest from JAR: ${(e as Error).message}`
      }, 400)
    }
    // Max apps never publish here (refused below for an existing one), so a jar carrying one is refused outright.
    if (maxAppEntry) {
      return ctx.json({ success: false, code: MAX_APP_IN_PLUGIN_CODE, error: MAX_APP_IN_PLUGIN_ERROR }, 400)
    }

    // Compute the authoritative SHA-256 by streaming the remote JAR. This is
    // the integrity anchor stored in the DB; the client-provided `body.sha256`
    // is a sanity check so a publisher who accidentally uploaded a different
    // JAR than they built locally gets told immediately.
    let computedSha256: string
    let totalBytes: number
    try {
      const hashed = await computeRemoteSha256(jarAsset.browser_download_url)
      computedSha256 = hashed.sha256
      totalBytes = hashed.totalBytes
    } catch (e) {
      return ctx.json({
        success: false,
        error: `Failed to compute JAR hash: ${(e as Error).message}`
      }, 502)
    }

    if (body.sha256.toLowerCase() !== computedSha256) {
      return ctx.json({
        success: false,
        error: `SHA-256 mismatch: client reported ${body.sha256.toLowerCase()}, server computed ${computedSha256}. The JAR on GitHub may not match what you built locally.`
      }, 400)
    }

    console.log(`Metadata-only publish: ${manifest.pluginId} v${manifest.version}`)

    // Reject dangling required permissions before creating any rows.
    const permCheck = await validateDeclaredPermissions(supabase, manifest)
    if (!permCheck.ok) {
      return ctx.json({ success: false, error: permCheck.error }, 400)
    }

    // Check if plugin already exists, unpublished rows included - see getPluginForPublish.
    const existingPlugin = await getPluginForPublish(supabase, manifest.pluginId)
    let pluginUuid: string
    let isNewPlugin = false

    if (existingPlugin) {
      // May they publish a version of THIS plugin - gated on the organisation it is already
      // recorded against, not on a fresh resolution of the caller's memberships.
      const authz = await authorizeVersionPublish(
        supabase,
        user,
        existingPlugin.authorId,
        await getPluginOrgId(supabase, existingPlugin.id),
        'Not authorized to publish to this plugin. You are not the owner.',
        manifest.pluginId
      )
      if (!authz.ok) {
        return ctx.json({ success: false, error: authz.error }, authz.status)
      }

      // Max apps publish only through POST /{pluginId}/version and /version/finalize, where the jar is checked for
      // content-only and the version waits for review. This path would finalize and sign it on the spot.
      if (existingPlugin.kind === 'max-app') {
        return ctx.json({
          success: false,
          error: 'This plugin is a Max app. Publish its versions with POST /{pluginId}/version and /version/finalize, where they are checked and reviewed.'
        }, 400)
      }

      pluginUuid = existingPlugin.id

      // Same republish rule as the /github path above.
      if (!existingPlugin.published) {
        console.log(`Re-publishing previously unpublished plugin ${manifest.pluginId}`)
      }

      await updatePlugin(supabase, pluginUuid, {
        displayName: manifest.displayName,
        description: manifest.description,
        homepageUrl: body.githubUrl,
        type: ((manifest.type as string) || 'panel').toLowerCase(),
        apiVersion: manifest.apiVersion,
        requiredPermissions: manifest.requiredPermissions || [],
        published: true
      })
    } else {
      isNewPlugin = true
      // Same rule as the other publish paths: manifest.author is
      // publisher-controlled text, so the display name is derived from the
      // authenticated user.
      const authorName = await getUserDisplayName(supabase, user.userId)

      // Which organisation owns it, and whether they may publish for it at all. The preflight
      // above only established that they can publish SOMEWHERE.
      const authz = await authorizeNewPluginPublish(supabase, user, body.orgId, manifest.pluginId)
      if (!authz.ok) {
        return ctx.json({ success: false, error: authz.error }, authz.status)
      }

      const result = await createPlugin(
        supabase,
        user.userId,
        authorName,
        manifest.pluginId,
        manifest.displayName,
        manifest.description || '',
        body.githubUrl,
        '',
        ((manifest.type as string) || 'panel').toLowerCase(),
        manifest.apiVersion || '1.0.0',
        manifest.requiredPermissions || [],
        authz.orgId,
        // An organisation publishing for itself lands on its own shelf, not the global one.
        authz.orgScoped ? 'org' : null
      )
      pluginUuid = result.id
    }

    // Set tags
    const tags = body.tags?.length ? body.tags : []
    if (tags.length > 0) {
      await setPluginTags(supabase, pluginUuid, tags)
    }

    const version = manifest.version

    // Check if version already exists. Same stale-pending reap as the two-step
    // path above (#912): this route also has a createVersion → finalize
    // window that a mid-request crash can strand.
    if (await versionExists(supabase, pluginUuid, version)) {
      const reaped = await deleteStalePendingVersion(supabase, pluginUuid, version)
        .catch((e) => {
          console.error('Error reaping stale pending version:', e)
          return false
        })
      if (!reaped) {
        return ctx.json({
          success: false,
          error: `Version ${version} already exists for ${manifest.pluginId}`
        }, 400)
      }
    }

    // Store the GitHub download URL directly as jar_path
    const jarPath = jarAsset.browser_download_url

    const changelog = body.changelog || release.body || ''
    const versionResult = await createVersion(
      supabase,
      pluginUuid,
      version,
      changelog,
      manifest.minBossVersion || '1.0.0',
      manifest.minIpcVersion || '1.0.0',
      manifest.dependencies || [],
      jarPath,
      manifest.minApiVersion || ''
    )

    // Persist the server-computed SHA-256 as the integrity anchor, paired
    // with the byte count actually streamed. `jarAsset.size` from the release
    // API is used only as a fallback (should equal `totalBytes`).
    await finalizeVersion(
      supabase,
      versionResult.id,
      computedSha256,
      totalBytes || jarAsset.size,
      manifest.pluginId,
      version
    )
    sendPlainPublishHook(manifest.pluginId, version, computedSha256)

    // Log API key usage
    if (user.apiKeyId) {
      await logApiKeyAction(
        supabase,
        user.apiKeyId,
        'publish',
        manifest.pluginId,
        ctx.req.raw,
        true
      )
    }

    console.log(`Successfully published ${manifest.pluginId} v${version} (metadata-only, GitHub-hosted JAR)`)

    // Auto-register the permissions this plugin introduces (ungranted; admin grants later).
    await registerDefinedPermissions(supabase, manifest)

    return ctx.json({
      success: true,
      pluginId: manifest.pluginId,
      displayName: manifest.displayName,
      version,
      created: isNewPlugin
    }, 201)
  } catch (error) {
    console.error('Error publishing metadata from GitHub:', error)
    return ctx.json({
      success: false,
      error: 'Internal server error'
    }, 500)
  }
})

export default publish

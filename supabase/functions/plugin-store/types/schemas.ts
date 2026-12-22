import { z } from "zod"

// ============================================================================
// Plugin Type Schema
// ============================================================================

export const PluginTypeSchema = z.enum(['panel', 'tab', 'hybrid', 'mixed', 'service'])

/**
 * plugins.kind. A `max-app` is a content-only jar carrying a Max app (META-INF/max-app/): finalize checks it holds
 * no code beyond one inert stub class and every version waits for review before it is signed or served.
 */
export const PluginKindSchema = z.enum(['plugin', 'max-app'])

/** plugin_versions.channel. beta and test are served only to callers plugin_channel_access allows. */
export const ReleaseChannelSchema = z.enum(['stable', 'beta', 'test'])

/**
 * ?kind= and ?channel= on the catalogue routes. Both optional with NO default: their absence is what keeps a route on
 * its old RPC, so a default here would change every existing caller's answer.
 */
export const CatalogueFilterQuerySchema = z.object({
  kind: PluginKindSchema.optional(),
  channel: ReleaseChannelSchema.optional()
})

/** ?channel= on the detail and download routes; absent = stable, exactly as before. */
export const ChannelQuerySchema = z.object({
  channel: ReleaseChannelSchema.optional()
})

// ============================================================================
// Browse Route Schemas
// ============================================================================

// The catalogue's paging bounds, defined once for both routes. The SQL wrappers clamp to the same
// page size and to a page of 1,000,000 (20260924180000), so no request a route accepts is changed
// there. CATALOGUE_PAGE_MAX is far below that: 10,000 pages of 100 is a million plugins, and a
// deeper page is refused here with a 400 rather than silently answered with an empty one.
export const CATALOGUE_PAGE_MAX = 10_000
export const CATALOGUE_PAGE_SIZE_MAX = 100

export const ListPluginsQuerySchema = z.object({
  page: z.coerce.number().int().min(1).max(CATALOGUE_PAGE_MAX).default(1),
  pageSize: z.coerce.number().int().min(1).max(CATALOGUE_PAGE_SIZE_MAX).default(20),
  sortBy: z.enum(['name', 'downloads', 'rating', 'newest', 'updated']).optional().default('downloads'),
  kind: PluginKindSchema.optional(),
  channel: ReleaseChannelSchema.optional()
})

export const SearchPluginsRequestSchema = z.object({
  query: z.string().max(200).optional().default(''),
  type: PluginTypeSchema.optional(),
  // Cap the array AND each tag, mirroring the 50-char per-tag cap on the
  // Publish* schemas. BossConsole#1249: an unbounded `tags` array was
  // concatenated into the SQL ILIKE filter and could amplify a DoS.
  tags: z.array(z.string().max(50)).max(20).optional(),
  minRating: z.number().min(0).max(5).optional().default(0),
  verifiedOnly: z.boolean().optional().default(false),
  page: z.number().int().min(1).max(CATALOGUE_PAGE_MAX).optional().default(1),
  pageSize: z.number().int().min(1).max(CATALOGUE_PAGE_SIZE_MAX).optional().default(20),
  sortBy: z.enum(['name', 'downloads', 'rating', 'newest', 'updated']).optional().default('downloads')
})

// GET /tags/popular's query (BossConsole#1253). `z.coerce.number()` alone was not enough: a
// non-numeric value coerces to NaN, JSON has no NaN so the RPC payload carries null, and
// PostgreSQL reads LIMIT NULL as LIMIT ALL. `.int()` rejects NaN, fractions and Infinity, and the
// bounds reject zero, negatives and anything past the cap, all before the handler runs. The SQL
// function clamps to the same range (20260922160000) for a caller that skips this route.
export const POPULAR_TAGS_LIMIT_MAX = 100

export const PopularTagsQuerySchema = z.object({
  limit: z.coerce.number().int().min(1).max(POPULAR_TAGS_LIMIT_MAX).default(20)
})

export const PluginListItemSchema = z.object({
  id: z.string().uuid(),
  pluginId: z.string(),
  displayName: z.string(),
  description: z.string(),
  author: z.string(),
  type: PluginTypeSchema,
  apiVersion: z.string(),
  verified: z.boolean(),
  iconUrl: z.string(),
  version: z.string().nullable(),
  rating: z.number(),
  ratingCount: z.number(),
  downloadCount: z.number(),
  tags: z.array(z.string()),
  updatedAt: z.string(),
  requiredPermissions: z.array(z.string()).optional().default([]),
  // Additive (20261125120100): absent from older rows' JSON, so optional.
  kind: PluginKindSchema.optional(),
  /** Only when a non-stable ?channel= was asked for: the channel `version` came from. */
  versionChannel: ReleaseChannelSchema.nullable().optional()
})

export const PluginListResponseSchema = z.object({
  plugins: z.array(PluginListItemSchema),
  totalCount: z.number(),
  page: z.number(),
  pageSize: z.number()
})

export const PluginScreenshotSchema = z.object({
  url: z.string(),
  caption: z.string()
})

// Intentionally NO `signature` here: listing is not a verification path —
// the signature travels only on the download response
// (DownloadInfoResponseSchema), where the host verifies it.
export const PluginVersionSchema = z.object({
  id: z.string().uuid(),
  version: z.string(),
  changelog: z.string(),
  minBossVersion: z.string(),
  minIpcVersion: z.string().default('1.0.0'),
  minApiVersion: z.string().default(''),
  jarSize: z.number(),
  sha256: z.string(),
  dependencies: z.array(z.object({
    pluginId: z.string(),
    versionRange: z.string()
  })),
  publishedAt: z.string(),
  downloadCount: z.number(),
  // Only with an explicit ?channel= (get_plugin_versions_channel).
  channel: ReleaseChannelSchema.optional(),
  reviewStatus: z.enum(['approved', 'pending_review', 'rejected']).optional(),
  reviewNote: z.string().nullable().optional()
})

export const PluginDetailResponseSchema = z.object({
  id: z.string().uuid(),
  pluginId: z.string(),
  displayName: z.string(),
  description: z.string(),
  authorId: z.string().uuid().nullable(),
  authorName: z.string(),
  homepageUrl: z.string(),
  iconUrl: z.string(),
  type: PluginTypeSchema,
  apiVersion: z.string(),
  verified: z.boolean(),
  createdAt: z.string(),
  updatedAt: z.string(),
  latestVersion: z.string().nullable(),
  avgRating: z.number(),
  ratingCount: z.number(),
  downloadCount: z.number(),
  tags: z.array(z.string()),
  screenshots: z.array(PluginScreenshotSchema),
  versions: z.array(PluginVersionSchema),
  requiredPermissions: z.array(z.string()).optional().default([])
})

// ============================================================================
// Download Route Schemas
// ============================================================================

export const DownloadInfoResponseSchema = z.object({
  downloadUrl: z.string().url(),
  sha256: z.string(),
  // Base64 store signature over the canonical anchor pluginId|version|sha256;
  // null for versions published before store signing. Declared here so any
  // future response validation/stripping cannot silently drop the field the
  // host's signature enforcement depends on.
  signature: z.string().nullable().optional(),
  version: z.string(),
  size: z.number(),
  versionId: z.string().uuid(),
  minIpcVersion: z.string().default('1.0.0'),
  requiredPermissions: z.array(z.string()).optional().default([]),
  /** Only when the served version is not on stable, or not approved (served only to who may have it). */
  channel: ReleaseChannelSchema.optional(),
  reviewStatus: z.enum(['approved', 'pending_review', 'rejected']).optional()
})

// ============================================================================
// Rating Route Schemas
// ============================================================================

export const RatePluginRequestSchema = z.object({
  rating: z.number().int().min(1).max(5),
  review: z.string().max(2000).optional().default('')
})

export const RatePluginResponseSchema = z.object({
  success: z.boolean(),
  ratingId: z.string().uuid().optional(),
  created: z.boolean().optional(),
  error: z.string().optional()
})

// ============================================================================
// Publish Route Schemas
// ============================================================================

export const PublishPluginRequestSchema = z.object({
  /**
   * Organisation to publish under. Optional, and AUTHORISED server-side against
   * `user_can_publish_org_plugin` - naming one you have no rights in is a 403, not a silent
   * fallback. Omitted means the server derives it: the API key's bound organisation, else your
   * single non-system organisation, else the boss organisation.
   */
  orgId: z.string().uuid('orgId must be a UUID').optional(),
  pluginId: z.string().min(3).max(100).regex(/^[a-z0-9.-]+$/i, 'Plugin ID must contain only alphanumeric characters, dots, and hyphens'),
  displayName: z.string().min(1).max(100),
  description: z.string().max(5000).optional().default(''),
  // Accepted but IGNORED: the stored author name is always derived from the
  // authenticated user, because a self-asserted name lets a publisher claim
  // an org or "BOSS Team" it does not belong to. Kept in the schema so
  // existing clients do not have to stop sending it.
  authorName: z.string().min(1).max(100).optional(),
  homepageUrl: z.string().url('homepageUrl must be a valid URL (required for publishing)'),
  iconUrl: z.union([z.string().url(), z.literal('')]).optional().default(''),
  type: PluginTypeSchema.optional().default('panel'),
  apiVersion: z.string().optional().default('1.0'),
  /** Set once at creation and never changed afterwards: making a reviewed app a 'plugin' would skip review. */
  kind: PluginKindSchema.optional().default('plugin'),
  tags: z.array(z.string().max(50)).max(10).optional().default([]),
  // Permissions the plugin requires (gated host-side) and the NEW ones it
  // introduces (auto-registered ungranted at publish). Optional; the GitHub
  // publish paths read these from the jar manifest instead.
  requiredPermissions: z.array(z.string().max(64)).max(50).optional().default([]),
  definedPermissions: z.array(z.object({
    name: z.string().max(64),
    description: z.string().max(500).optional().default('')
  })).max(50).optional().default([])
})

export const PublishPluginResponseSchema = z.object({
  success: z.boolean(),
  id: z.string().uuid().optional(),
  pluginId: z.string().optional(),
  error: z.string().optional()
})

export const PublishVersionRequestSchema = z.object({
  version: z.string().regex(/^\d+\.\d+\.\d+$/, 'Version must be in semver format (e.g., 1.0.0)'),
  changelog: z.string().max(5000).optional().default(''),
  minBossVersion: z.string().optional().default('1.0.0'),
  minIpcVersion: z.string().optional().default('1.0.0'),
  minApiVersion: z.string().optional().default(''),
  dependencies: z.array(z.object({
    pluginId: z.string(),
    versionRange: z.string()
  })).optional().default([]),
  // Optional (no default): when present, refreshes the plugin's install gate to
  // this version's manifest value ("latest wins"). Absent ⇒ leave unchanged, so
  // older clients that don't send it don't wipe an existing gate.
  requiredPermissions: z.array(z.string().max(64)).max(50).optional(),
  /** Release channel. stable is what everybody gets; beta and test only the publisher's org and testers. */
  channel: ReleaseChannelSchema.optional().default('stable')
})

export const PublishVersionResponseSchema = z.object({
  success: z.boolean(),
  versionId: z.string().uuid().optional(),
  uploadUrl: z.string().url().optional(),
  error: z.string().optional()
})

export const FinalizeVersionRequestSchema = z.object({
  versionId: z.string().uuid(),
  sha256: z.string().length(64, 'SHA-256 hash must be 64 characters'),
  jarSize: z.number().int().positive()
})

export const FinalizeVersionResponseSchema = z.object({
  success: z.boolean(),
  error: z.string().optional(),
  /** Machine-readable refusal (Max app content check), e.g. max_app_extra_class. */
  code: z.string().optional(),
  /** approved (signed) for a plugin; pending_review (unsigned) for a Max app until a reviewer approves it. */
  reviewStatus: z.enum(['approved', 'pending_review']).optional()
})

// ============================================================================
// Simplified GitHub Publish Schema
// ============================================================================

/**
 * GitHub URL guard. BossConsole#1250: the previous `url.includes('github.com')`
 * accepted any URL whose text contained the substring (query string, fragment,
 * `github.com.evil.example` subdomain), because it was a substring check on
 * the URL text rather than a parse of the hostname. The data layer
 * (`parseGitHubUrl`) would refuse those URLs anyway, but the schema-level
 * check is what the publisher's UI sees, and a wrong schema answer fails the
 * whole validation step. Parse the URL and require the host to be exactly
 * `github.com`.
 */
function isGitHubHost(url: string): boolean {
  try {
    return new URL(url).hostname === "github.com"
  } catch {
    return false
  }
}

export const PublishFromGitHubRequestSchema = z.object({
  /**
   * Organisation to publish under. Optional, and AUTHORISED server-side against
   * `user_can_publish_org_plugin` - naming one you have no rights in is a 403, not a silent
   * fallback. Omitted means the server derives it: the API key's bound organisation, else your
   * single non-system organisation, else the boss organisation.
   */
  orgId: z.string().uuid('orgId must be a UUID').optional(),
  githubUrl: z.string().url('Must be a valid GitHub URL').refine(
    isGitHubHost,
    'URL must be a GitHub repository URL'
  ),
  changelog: z.string().max(5000).optional(),
  tags: z.array(z.string().max(50)).max(10).optional().default([])
})

export const PublishFromGitHubResponseSchema = z.object({
  success: z.boolean(),
  pluginId: z.string().optional(),
  displayName: z.string().optional(),
  version: z.string().optional(),
  created: z.boolean().optional(), // true if new plugin, false if updated
  error: z.string().optional()
})

// ============================================================================
// GitHub Metadata-Only Publish Schema (for large JARs)
// ============================================================================

export const PublishFromGitHubMetadataRequestSchema = z.object({
  /**
   * Organisation to publish under. Optional, and AUTHORISED server-side against
   * `user_can_publish_org_plugin` - naming one you have no rights in is a 403, not a silent
   * fallback. Omitted means the server derives it: the API key's bound organisation, else your
   * single non-system organisation, else the boss organisation.
   */
  orgId: z.string().uuid('orgId must be a UUID').optional(),
  githubUrl: z.string().url('Must be a valid GitHub URL').refine(
    isGitHubHost,
    'URL must be a GitHub repository URL'
  ),
  // Client-provided SHA-256 of the JAR (hex, 64 chars). The server does not
  // download the JAR on this path, so the publisher must supply the hash that
  // clients will verify against. Paired with the server-side manifest
  // extraction below, this closes both integrity and spoofing gaps.
  sha256: z.string().regex(
    /^[0-9a-fA-F]{64}$/,
    'sha256 must be a 64-character hex string'
  ),
  changelog: z.string().max(5000).optional(),
  tags: z.array(z.string().max(50)).max(10).optional().default([])
})

export const PublishFromGitHubMetadataResponseSchema = z.object({
  success: z.boolean(),
  pluginId: z.string().optional(),
  displayName: z.string().optional(),
  version: z.string().optional(),
  created: z.boolean().optional(),
  error: z.string().optional()
})

// ============================================================================
// Release Candidate Schemas
// ============================================================================

const Sha256Schema = z.string().regex(/^[0-9a-fA-F]{64}$/, 'sha256 must be a 64-character hex string')
  .transform((s) => s.toLowerCase())

export const CandidateStateSchema = z.enum(['uploading', 'ready', 'promoted', 'withdrawn'])

export const CreateCandidateRequestSchema = z.object({
  pluginId: z.string().min(3).max(100).regex(/^[a-z0-9.-]+$/i),
  version: z.string().max(40).regex(/^\d+\.\d+\.\d+$/, 'Version must be in semver format (e.g., 1.0.0)'),
  sha256: Sha256Schema,
  // The bucket's own limit; checked here so CI learns it before it uploads.
  jarSize: z.number().int().positive().max(50 * 1024 * 1024),
  repo: z.string().max(200).regex(/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/, 'repo must be owner/name'),
  commit: z.string().regex(/^[0-9a-f]{40}$/, 'commit must be a full lower-case commit SHA'),
  /** The merge commit's time, epoch ms. Passed on to the provisioner as the start of the rollout clock. */
  mergedAt: z.number().int().positive().max(8_640_000_000_000_000).optional()
})

export const CandidateIdParamSchema = z.object({ candidateId: z.string().uuid() })

export const ListCandidatesQuerySchema = z.object({
  pluginId: z.string().min(1).max(100),
  state: CandidateStateSchema.optional().default('ready')
})

export const PromoteCandidateRequestSchema = z.object({
  sha256: Sha256Schema,
  changelog: z.string().max(5000).optional().default('')
})

export const WithdrawCandidateRequestSchema = z.object({
  reason: z.enum(['tests_failed', 'build_failed', 'superseded', 'cancelled', 'manual'])
})

export const CandidateStateResponseSchema = z.object({
  success: z.literal(true),
  candidateId: z.string().uuid(),
  state: CandidateStateSchema,
  /** Create, while the jar is still to be uploaded: PUT it here. */
  uploadUrl: z.string().optional(),
  sha256: z.string().optional(),
  expiresAt: z.string().nullable().optional(),
  version: z.string().optional(),
  versionId: z.string().nullable().optional()
})

export const CandidateSchema = z.object({
  candidateId: z.string().uuid(),
  pluginId: z.string(),
  version: z.string(),
  sha256: z.string(),
  jarSize: z.number(),
  repo: z.string(),
  commit: z.string(),
  state: CandidateStateSchema,
  createdAt: z.string(),
  readyAt: z.string().nullable(),
  expiresAt: z.string().nullable(),
  /** Signed, valid one hour. Only for a ready or promoted candidate, and only when reading one. */
  downloadUrl: z.string().optional()
})

export const CandidateResponseSchema = z.object({ success: z.literal(true), candidate: CandidateSchema })
export const CandidateListResponseSchema = z.object({ success: z.literal(true), candidates: z.array(CandidateSchema) })

/** `code` is what callers branch on; a request that fails its schema answers 400 without one. */
export const CandidateErrorSchema = z.object({
  success: z.literal(false).optional(),
  error: z.string(),
  code: z.string().optional()
})

// ============================================================================
// Common Schemas
// ============================================================================

export const ErrorResponseSchema = z.object({
  error: z.string()
})

export const PopularTagsResponseSchema = z.object({
  tags: z.array(z.object({
    tag: z.string(),
    count: z.number()
  }))
})

import type { SupabaseClient } from "@supabase/supabase-js"
import type { PluginManifest } from "../types/plugin.ts"

/**
 * Release candidates (public.plugin_release_candidates). The state rules live in the plugin_candidate_* SQL functions,
 * each of which moves one candidate under a row lock; this file only calls them and reads rows.
 */

export type CandidateState = "uploading" | "ready" | "promoted" | "withdrawn"

/** What promote writes to the catalogue, plus the permissions it registers. Read from the verified jar. */
export type CandidateManifest = Pick<
  PluginManifest,
  | "displayName" | "description" | "homepageUrl" | "iconUrl" | "apiVersion" | "minBossVersion" | "minIpcVersion"
  | "minApiVersion" | "dependencies" | "requiredPermissions" | "definedPermissions"
> & { type: string }

export interface CandidateRow {
  id: string
  plugin_id: string
  version: string
  sha256: string
  jar_size: number
  repo: string
  commit_sha: string
  merged_at: string | null
  jar_path: string
  state: CandidateState
  manifest: CandidateManifest | null
  version_id: string | null
  created_at: string
  ready_at: string | null
  expires_at: string | null
}

export type CandidateErrorCode =
  | "plugin_not_found" | "version_exists" | "candidate_not_found" | "candidate_withdrawn" | "candidate_expired"
  | "candidate_not_ready" | "sha256_mismatch" | "already_promoted"

export type CandidateResult =
  | { ok: true; candidate: CandidateRow; changed: boolean; wasReady: boolean; removed: string[] }
  | { ok: false; code: CandidateErrorCode; removed: string[] }

async function call(supabase: SupabaseClient, fn: string, args: Record<string, unknown>): Promise<CandidateResult> {
  const { data, error } = await supabase.rpc(fn, args)
  if (error || !data) {
    console.error(`${fn} failed:`, error)
    throw new Error(`${fn} failed`)
  }
  const removed: string[] = data.removed ?? []
  if (data.error) return { ok: false, code: data.error, removed }
  return {
    ok: true,
    candidate: data.candidate,
    changed: data.changed ?? data.created ?? false,
    wasReady: data.was_ready ?? false,
    removed,
  }
}

export interface NewCandidate {
  version: string
  sha256: string
  jarSize: number
  repo: string
  commit: string
  mergedAt?: number
}

export function createCandidate(supabase: SupabaseClient, pluginUuid: string, c: NewCandidate): Promise<CandidateResult> {
  return call(supabase, "plugin_candidate_create", {
    p_plugin_uuid: pluginUuid,
    p_version: c.version,
    p_sha256: c.sha256,
    p_jar_size: c.jarSize,
    p_repo: c.repo,
    p_commit: c.commit,
    p_merged_at: c.mergedAt === undefined ? null : new Date(c.mergedAt).toISOString(),
  })
}

export function markCandidateReady(
  supabase: SupabaseClient,
  id: string,
  sha256: string,
  jarSize: number,
  manifest: CandidateManifest,
): Promise<CandidateResult> {
  return call(supabase, "plugin_candidate_ready", {
    p_candidate_id: id,
    p_sha256: sha256,
    p_jar_size: jarSize,
    p_manifest: manifest,
  })
}

export function promoteCandidate(
  supabase: SupabaseClient,
  id: string,
  sha256: string,
  signature: string | null,
  changelog: string,
): Promise<CandidateResult> {
  return call(supabase, "plugin_candidate_promote", {
    p_candidate_id: id,
    p_sha256: sha256,
    p_signature: signature,
    p_changelog: changelog,
  })
}

export function withdrawCandidate(supabase: SupabaseClient, id: string, reason: string): Promise<CandidateResult> {
  return call(supabase, "plugin_candidate_withdraw", { p_candidate_id: id, p_reason: reason })
}

export async function getCandidate(supabase: SupabaseClient, id: string): Promise<CandidateRow | null> {
  const { data, error } = await supabase.from("plugin_release_candidates").select("*").eq("id", id).maybeSingle()
  if (error) {
    console.error("Error reading candidate:", error)
    throw new Error("Failed to read candidate")
  }
  return data
}

/** Newest first, at most 20. A ready candidate past its expiry cannot be promoted, so it is not listed as ready. */
export async function listCandidates(
  supabase: SupabaseClient,
  pluginUuid: string,
  state: CandidateState,
  now: number = Date.now(),
): Promise<CandidateRow[]> {
  let query = supabase.from("plugin_release_candidates").select("*").eq("plugin_id", pluginUuid).eq("state", state)
  if (state === "ready") query = query.gt("expires_at", new Date(now).toISOString())
  const { data, error } = await query.order("created_at", { ascending: false }).limit(20)
  if (error) {
    console.error("Error listing candidates:", error)
    throw new Error("Failed to list candidates")
  }
  return data ?? []
}

export function candidateManifest(m: PluginManifest): CandidateManifest {
  return {
    displayName: m.displayName,
    description: m.description,
    homepageUrl: m.url || m.homepageUrl,
    iconUrl: m.iconUrl,
    type: ((m.type as string) || "panel").toLowerCase(),
    apiVersion: m.apiVersion,
    minBossVersion: m.minBossVersion,
    minIpcVersion: m.minIpcVersion,
    minApiVersion: m.minApiVersion,
    dependencies: m.dependencies ?? [],
    requiredPermissions: m.requiredPermissions ?? [],
    definedPermissions: m.definedPermissions ?? [],
  }
}

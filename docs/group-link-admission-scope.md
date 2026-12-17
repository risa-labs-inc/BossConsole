# Group-link admission scope

This accompanies Max PR323. It changes no independently accepted direct peer's Operate policy. A new group Join grants `group_link`: Max runs direct asks read-only and permits authenticated group envelopes subject to the group's membership checks. Pending or declined direct requests do not become direct Operate grants by joining a group. An existing accepted direct grant remains direct.

Max must durably reserve the member and capacity before calling `share_link_admit_group`. A definite rejection releases the reservation. An uncertain response retains it for retry after a timeout or restart; no invitation or group payload is sent before the remote confirmation and final local durable save. The RPC is idempotent by token and subject. A replay of a committed admission succeeds even after expiry or revocation, so the hub can settle a lost successful response. Fresh admissions after revocation are rejected.

The migration refuses group links on the legacy `share_link_admit` contract, while preserving its non-group behavior. Deploy the compatible front door first, then this platform contract and compatible Max together. Old Max builds fail closed on Join during an upgrade window; new Max builds retain pending reservations while the new RPC is unavailable. Neither repository PR authorizes a production migration, release or pod update.

Previously accepted direct rows retain `origin=direct`; SQL cannot infer whether a preexisting ordinary accepted link was independent consent or an old group admission. Any such historical broad grants require a separate operator audit and owner decision. Do not downgrade them speculatively. A group-only connection can be ended through the existing revoke flow; broadening it uses the explicit direct connection consent flow, never the group Join.

Validation: `supabase/tests/group_link_admission_scope_test.sql` covers scope, direct preservation, caps, retry, post-revoke replay and grants. A local PostgreSQL/PGlite harness executed the actual baseline and new migration with minimal host-schema fixtures, including the real directory query; this is not production or full-Supabase migration certification.

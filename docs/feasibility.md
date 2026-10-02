# Quota feasibility

> **Resolved 2026-10-01.** Gates A and B are closed for this owner's setup, and the approach for Gate C changed. See [PLAN.md](../PLAN.md) for current decisions. The rest of this document is historical research from 2026-09-18 to 09-19.
>
> - **Codex:** a live `account/rateLimits/read` through `codex app-server` (0.159.3) returned a weekly window and a non-empty `accountId`.
> - **Claude:** the owner chose to follow the active Claude Code login. Quota reads the Keychain item read-only and calls `/api/oauth/usage` and `/api/oauth/profile`. It never refreshes tokens, so the claude-swap side-effect and slot-identity blockers no longer apply. Identity is the profile account UUID, which matched `~/.claude.json`.
> - **Gate C (two accounts):** the owner logs out and back in rather than keeping two logins, so only the signed-in account is live. The other keeps its last reading and is marked stale once its reset passes.
> - **Sandbox:** the companion app is no longer sandboxed, because it runs the Codex CLI and reads the Keychain item. The widget stays sandboxed.

Reviewed 2026-09-18–19. **Prototype; all three live feasibility gates remain open.** No user credentials, browser profiles, or raw authentication responses were read. No live provider request was made.

## Latest installation evidence and acceptance record — 2026-09-19

The owner’s later desktop screenshot shows all three synthetic accounts and snapshot revision 2. This establishes desktop placement and extension snapshot reading. The historical failed signing and absent-gallery observations below do not invalidate that later evidence. The successful build’s signature/entitlements have not been independently inspected; do not assume the previous local override or certificate failure describes the current setup.

| Check | Evidence / remaining action |
| --- | --- |
| Desktop placement and snapshot reading | Owner screenshot: three demo accounts, revision 2 |
| Successful-build personal signing | Record team ownership/configuration; no work identity use authorized |
| Current menu-bar panel | Pending owner visual check; verify three cards and DEMO badge |
| Publish reload | Record panel revision, desktop revision before/after, and elapsed time |
| Clear reload | Clear advances revision; verify empty panel and eventual empty widget with matching revision |
| Republish | Verify a higher revision and restored synthetic cards |
| Deep link | Click widget with setup closed; verify setup opens |
| Lifecycle | Close setup and reopen from gear; confirm menu remains; quit explicitly |

The updated probe displays revisions for empty snapshots, surfaces action failures in the panel, and refuses oversized writes or overflowing revisions while preserving existing data. Invalid caches are not silently replaced during publish/clear. `make check` passed on 2026-09-19 after these changes (snapshot tests and unsigned app/extension build). Regression tests use temporary files only. These checks do not complete live account-access gates.

## Historical follow-up: owner-run installation probe, 2026-09-19

The owner selected their Personal Team for both targets, launched the companion from Xcode, and obtained successful snapshot revision 1 readback. The widget gallery showed no Quota entry. Read-only inspection found the running build's app and extension were linker/ad-hoc signed with no team and no embedded entitlements; PluginKit returned no registration for this widget. Consequently the app's file readback is not proof of authorized App Group sharing.

The inherited `CODE_SIGNING_ALLOWED=NO` setting remained active after the Xcode team selection. An ignored local configuration now enables manual signing for only the owner-selected Personal Team. A signing build outside the sandbox failed for both targets: no matching development certificate with a private key. No certificate was created, revoked, or used; no automatic provisioning ran. At that point, the build required a usable personal development certificate. The work-team identity remains out of scope. The environment/signing notes below describe the earlier baseline unless superseded here.

## Environment and evidence

| Item | Observed result |
| --- | --- |
| Repository | Empty Git repository at start; no applicable AGENTS.md found |
| Mac | macOS 26.5.2, build 25F84, Apple Silicon |
| Xcode | 26.4, build 17E192; `/Applications/Xcode.app/Contents/Developer` |
| Swift | Apple Swift 6.3 |
| Minimum target | macOS 14, for native desktop widgets and widget container background API |
| Codex | `codex-cli 0.155.1`; local JSON schema generated without logging in or starting a server |
| Claude CLI | A command shim exists; no CLI invocation or authentication inspection performed |
| claude-swap | `cswap` not found on PATH; not installed by this project |
| Signing inspection | Sandbox initially reported zero identities. A later authorized read-only check outside the sandbox found an Apple Development identity. Ownership/team association has NOT been verified |
| Compilation | Unsigned app + embedded extension build succeeded. A separate default build produced an ad-hoc signature with `TeamIdentifier=not set`; it did not use the development identity |
| Shared store tests | Temporary-directory tests pass; later owner screenshot establishes extension snapshot reading; signature authorization not independently inspected |

The owner then explicitly asked to protect a potentially work-associated Apple identity. The attempted follow-up certificate-metadata check was interrupted; no usable team information was obtained. **Do not use the existing identity.** Project defaults now disable signing and leave the development team empty. Neither build uploaded anything or requested automatic provisioning. No GUI launch, desktop placement, certificate modification, or App Group registration was performed.

## Gate A — native installation

The checked-in project contains a real `com.apple.product-type.application` target and a `com.apple.product-type.app-extension` target. The latter declares `com.apple.widgetkit-extension`, is embedded under the host app's `Contents/PlugIns`, and supports `.systemLarge`.

| Setting | Value / intended configuration |
| --- | --- |
| App identifier | `com.luca.Quota` (local working identifier) |
| Extension identifier | `com.luca.Quota.Widget` |
| App Group | `$(DEVELOPMENT_TEAM).com.luca.Quota.shared`; deliberately unusable without a real team |
| Both entitlements | `com.apple.security.app-sandbox`, `com.apple.security.application-groups` |
| Networking | None in prototype; no outgoing network entitlement needed |
| Signing default | `CODE_SIGNING_ALLOWED=NO`; manual style; no team |
| Credentials in shared data | None; only labels, UUIDs, quota windows, timestamps, demo flag and revision |

Apple supports team-prefixed macOS App Groups without registering a group or provisioning it, but requires the signature's developer team to match. `group.` identifiers instead require matching provisioning. This does **not** establish that any arbitrary personal/free signing setup will work here. Choose and verify a personal team first. See [Apple App Group container access](https://developer.apple.com/documentation/xcode/accessing-app-group-containers) and [configuring groups](https://developer.apple.com/documentation/xcode/configuring-app-groups).

Future installation procedure, only after explicit personal-team approval:

1. Verify the chosen identity belongs to the owner's personal team, independently of work.
2. Configure matching team, Apple Development identity, and App Group for both targets using ignored `Quota/Configuration/Local.xcconfig`. Explicitly enable signing for this build. Do not enable automatic provisioning as an incidental fix.
3. Build and inspect both signatures and expanded entitlements. Reject empty/mismatched team or group identifiers.
4. Install/run the app at an owner-approved location; publish a demo snapshot. The app must confirm successful shared readback.
5. In desktop **Edit Widgets**, find Quota and place the large widget. Record appearance and revision.
6. Publish again and observe the new revision eventually. Record the elapsed time without assuming a deadline or guaranteed live updates.
7. Clear the demo and confirm the empty state eventually appears; test the deep link and menu/window/quit behavior.

A regular temporary-directory test is not proof of entitlement access. The build's registration step is not evidence of gallery visibility. Apple controls widget refresh timing; see [Keeping a widget up to date](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date) and [WidgetCenter](https://developer.apple.com/documentation/widgetkit/widgetcenter).

## Gate B — usage sources

### Codex: preferred candidate, not connected

The documented [Codex app-server interface](https://developers.openai.com/codex/app-server) exposes `account/rateLimits/read`. This is the candidate for Codex subscription limits; API-key billing and conversation/token estimates are outside scope.

| Question | Finding |
| --- | --- |
| Authorization | Future explicit opt-in to a fixed local Codex executable and its user-selected source/profile; no silent ambient-account probing |
| Identity | Installed 0.155.1 schema includes nullable `accountId` on the usage response. Require a nonempty ID and pin it to the local account UUID; reject mismatch or missing ID. `account/read` email alone is insufficient |
| Usage | Local schema includes primary/secondary windows and `rateLimitsByLimitId`; normalize only returned buckets/windows and avoid counting the compatibility view twice |
| Resets | `usedPercent`, `windowDurationMins`, `resetsAt` in Unix seconds; validate optional values |
| Durability | Codex owns authentication. Authorization failures must stop retries and request user reconnection. App-server lifecycle/refresh side effects still need a verified ownership strategy |
| Ownership | Quota stores a source reference, never copies or rotates Codex tokens itself |
| Constraints | Documented first-party interface; installed CLI still labels app-server experimental. Pin/test supported schema and executable version |
| Compatibility | Arbitrary external tool execution and credential access are not established under the sandboxed probe. Likely requires a deliberately nonsandboxed companion or narrowly defined helper; widget remains sandboxed. No such change is implemented |

Local schema inspection, not an account read, established these field names. Require bounded execution/output, fixed argument arrays, no shell, no inference thread creation, no login/logout/reset-credit mutations, and no raw output logging. Recheck identity on every response; a global CLI account change must fail closed. No live compatibility or reading comparison has been performed.

### Claude source comparison

| Source | Authentication / identity | Usage and resets | Expiry / ownership | Constraints / compatibility |
| --- | --- | --- | --- | --- |
| Documented subscription API | No suitable general third-party quota interface established by this research | Unverified | Unverified | Admin API spend/token reporting is a different product |
| Existing Claude CLI session | Explicit external-tool consent would be required; ambient identity changes | Interactive status is not yet a verified bounded JSON source | Claude Code owns tokens | One global session does not prove two-account isolation; do not switch it |
| Internal OAuth endpoints | Explicit credentials with profile scope; profile identity must be verified | Candidate `/api/oauth/usage`, session/weekly/model windows and reset fields | Existing tool must own refresh, or separately authorized app-owned login is needed | Implementation evidence, not a documented access guarantee; no live verification |
| Internal website endpoints | Explicit independent web sessions and organization/account identity | Candidate organization usage endpoint with returned windows/resets | Sessions expire; app-owned cookie flow would require deliberate reconnect | No browser scanning; no supported durable native login established; network challenges possible |
| `claude-swap --list --json` | External opt-in; numeric slot plus display metadata/organization UUID | Schema v1 percentages, optional scoped windows, reset timestamps, measurement timestamps | External tool owns storage and may refresh credentials during list | Not strictly read-only; stable per-user identity unresolved; arbitrary executable access incompatible with assuming sandbox inheritance just works |

The internal endpoint candidates come from [CodexBar's Claude implementation documentation](https://github.com/steipete/CodexBar/blob/main/docs/claude.md), not a successful request on this Mac. They are not selected as established public APIs. [Anthropic's authentication guidance](https://support.claude.com/en/articles/13189465-log-in-to-your-claude-account) does not establish a supported third-party subscription-quota API for this project. An API billing key is not a substitute.

### Claude external adapter: precise blocker

[CodexBar's multi-account design](https://github.com/steipete/CodexBar/blob/main/docs/claude-multi-account-and-status-items.md) motivates a credential-free adapter and external ownership. However, source inspection of **claude-swap commit `7187ce83b444c6af7b61ec8ee092623566a2d8fa`** (project version `0.27.0b1`) identified two unresolved requirements:

1. **Listing has credential side effects.** `list_accounts` collects stale usage, and `_fetch_account_usage` routes active-account reads through refresh handling. `consume_backup_grant` can consume a refresh grant and persist successors. Fixed list arguments do not make this dependency strictly read-only. Its own lock/ownership design needs review and live verification; Quota must not assume it cannot conflict with Claude Code.
2. **Slots are not immutable user identities.** The JSON account row exposes number, email, organization UUID, and display fields, but no immutable per-user account ID. Slots can be moved/replaced. Organization IDs may be shared; email cannot be the sole identity key. Pinning just a slot would not meet the requested identity guarantees.

Source: [list/fetch/refresh implementation](https://github.com/realiti4/claude-swap/blob/7187ce83b444c6af7b61ec8ee092623566a2d8fa/src/claude_swap/switcher.py), [JSON projection](https://github.com/realiti4/claude-swap/blob/7187ce83b444c6af7b61ec8ee092623566a2d8fa/src/claude_swap/json_output.py), and [upstream setup/slot commands](https://github.com/realiti4/claude-swap/blob/7187ce83b444c6af7b61ec8ee092623566a2d8fa/README.md). No external executable was installed or run.

**Selected approach:** keep live Claude integration disabled pending a bounded, identity-safe source. Prefer an externally owned export with stable account IDs, measurement timestamps, and a verified read-only retrieval contract. That contract is a proposed requirement, not an existing verified feature.

Trade-offs available for a later owner decision:

- Retain strict read-only integration: requires a suitable export/interface; may sacrifice automatic freshness until the credential owner refreshes.
- Accept an external credential manager that refreshes internally: requires explicit consent, identity improvements, ownership/locking verification, and independent-account live tests. The current request does not authorize this change.
- Explore separate app-owned sessions: larger authentication/security work, expiry/reconnect burden, and unverified internal endpoints; not assumed supported.

No approach should repeatedly switch the global Claude login.

## Gate C — two independent Claude accounts

All live checks remain **NOT RUN**: independent A/B registration; no overwrite; correct account identity; A fetch never uses B credentials; expired A with healthy B; refresh ownership under concurrent Claude Code activity; external active-login changes; slot move/replacement detection; reconnect while a fetch is pending; removal during a fetch. Mocked account separation would not establish durable authorization.

Do not expand the settings UI until these blockers are resolved. The current app contains only synthetic installation controls.

## Verification and limits

`make check` compiles both targets and runs temporary-file snapshot tests. Covered: deterministic three-account fixture; round-trip; missing/corrupt cache; unknown schema rejection; invalid percentages; missing quota/reset values; duplicate IDs; rejected-write preservation; malformed timestamps; oversized cache; unknown additive fields; empty snapshot after clear; increasing publish/clear/republish revisions; revision overflow; oversized-write and corrupt-cache preservation.

Unverified: successful-build signing details, App Group authorization, gallery flow, eventual revision transitions, deep link, GUI lifecycle, all provider access, account isolation, network failure recovery, rate limiting, sleep/wake, accessibility, and live stale/reset presentation. Those are not implemented MVP features disguised as passing tests.

Snapshot generation and successful-fetch timestamps are distinct. The probe always labels its measurements as synthetic. No background provider refresh runs, either with the window closed or open. Quitting cannot produce new usage. Future production timelines must age each account's last successful reading and mark passed resets as awaiting refresh without inventing zero usage.

## License and reuse

CodexBar's reviewed license is [MIT, copyright Peter Steinberger](https://github.com/steipete/CodexBar/blob/main/LICENSE). claude-swap's reviewed project metadata declares MIT. These projects informed research; no source code was copied, bundled, or linked into Quota. Preserve upstream notices if meaningful code reuse is introduced later. Reverify licenses at the exact selected dependency revision before distribution.

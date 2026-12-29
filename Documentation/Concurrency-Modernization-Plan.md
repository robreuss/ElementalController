# ElementalController concurrency modernization

Status: implemented. This document preserves the authorized implementation brief and starting audit; see [Concurrency-Verification.md](Concurrency-Verification.md) for current source, test, build and acceptance evidence.

## Outcome

Prepare a tested, documented upgrade that can be pushed to `robreuss/ElementalController` and used beyond Rover. Preserve the compact TCP/UDP wire protocol and callback API while adding asynchronous interfaces over an execution path independent of UI rendering. Migrate Rover's critical consumers so the improvement is demonstrated in a real application.

## Audited starting point

- Checkout: `/Volumes/Personal/Development/Rover/ElementalController`, existing `master`, audited HEAD `e3235c8`. Origin uses GitHub SSH. Verify current state and outstanding commits before editing.
- `Element.executeHandlers`, `DeviceEvent`, `ServiceEvent` and browser discovery synchronously deliver application handlers on the main thread. TCP readers therefore wait for UI work. UDP and connection setup also cross the main thread.
- `Element` contains mutable `Any` read/write values. An asynchronous callback cannot safely receive that mutable object after subsequent messages have overwritten its value.
- Existing socket code already has serialized whole-frame writes, bounded write deadlines, nonblocking reads, connection retirement and reconnect regression tests. Preserve those contracts and wire format.
- The manifest declares Swift tools 5.1. The front Pi currently has Swift 5.5.2 on aarch64 Linux. Supporting callbacks alongside async APIs does not imply continued compilation with Swift 5.1; document and verify the chosen compiler/platform requirements.
- Rover has handler registrations across 22 consumer files. The immediate migration priority is telemetry, ownership, supervision, freshness and actuation, rather than migrating every display callback at once.
- A recent cockpit fix batches chart drawing and avoids redundant button updates. It reduces load but does not remove the framework's synchronous main-thread dependency.

## Required design properties

1. Reception, message parsing, receipt timestamping, connection generation tracking and bounded delivery operate independently of the UI thread. Application handlers cannot block socket draining. Preserve original receipt age through queues; delayed delivery is not fresh telemetry.
2. Introduce immutable, concurrency-safe event/value snapshots. Represent every supported wire value without passing mutable `Element`, `Device` or `Any` across isolation boundaries. Include stable device/connection identity, local monotonic capture time and ordered sequence information.
3. Keep one shared transport/state implementation. Offer callback adapters and async event consumption over it. Preserve documented legacy main-thread callbacks, per-connection event ordering, per-frame values and setup-before-handshake behavior. Audit code that relies on object identity, mutation, or cross-element state rather than silently changing those semantics.
4. Define bounded buffering, cancellation, termination, overflow and multicast/subscriber behavior. Displays may explicitly opt into latest-value coalescing. Commands and lifecycle events cannot be silently lost. Avoid unlimited queues and one unstructured task per message.
5. Awaitable connection and send operations must preserve cancellation, write serialization, whole-frame deadlines, exactly-once lifecycle events and stale-connection fencing. Clarify that a successful send is local transport completion, not remote application acknowledgement. Keep blocking socket operations away from actor/UI executors.
6. Serialize connection and control state consistently. Actors are appropriate where they simplify ownership; dedicated queues/locks may remain for socket loops and compatibility. Account for actor reentrancy and shutdown races explicitly.
7. Discovery may use platform run loops where required. Distinguish discovery/setup availability from established control-loop independence. Establish an independent path for disconnect/fault observations even when UI callbacks are delayed.
8. Rover safety must remain fail-closed. An independent timer cannot renew old motion without fresh source observations and valid control progress. Preserve or tighten existing command/AR/motor expiry, explicit arming, owner-session confirmation and generation fencing. UI updates consume snapshots and never own control liveness.
9. Capture outgoing payload length and bytes atomically at submission. `encodeAsMessage` currently reads mutable serialization separately for length and payload; moving the send to another executor must not produce mismatched frames. Bound raw TCP frame accumulation as well as application event queues, with configurable limits suitable for existing images/mesh payloads.
10. Preserve legacy object identity by applying captured incoming values immediately before each ordered legacy callback. Connection truth and retirement must be recorded independently before deferred UI notifications. Treat TCP and UDP generation fencing together, while documenting that UDP provides no total ordering or reliable delivery across transports.

## Implementation milestones

### 1. Audit, contracts and independent delivery core

Record callback/lifecycle/wire contracts and baseline tests. Implement immutable reception events, explicit state ownership and bounded delivery. Retain the current socket framing/backend where practical. Add regression tests before replacing the existing main-thread coupling.

### 2. Public callback and async APIs

Add documented async stream/subscription and connection/send APIs. Make callback adapters use the same core. Choose clear names/availability so overload resolution does not accidentally change existing call sites. Provide examples for UI, headless control and Linux services, plus migration and buffering guidance.

### 3. Rover integration

Move critical motor telemetry, ownership, supervision and command production to independent execution. Audit both the Mac and onboard iPhone; `SafetyDriveClient` currently assumes main-thread confinement, and the phone uses main-actor framework access around a serial safety policy. Explicitly separate RealityKit/AR platform work from control freshness and expiry. Preserve independent Pi expiry protection. Migrate consumers incrementally and keep display work on the UI thread.

### 4. Verification and GitHub delivery

Complete the matrix below, document actual results and any remaining physical acceptance, then create narrow commits and push. Update the Rover submodule pointer and task-owned integration files when appropriate. Refresh the public README with tested toolchains/platforms, current examples, callback/async behavior and honest limits. Do not publish unsupported latency or platform claims.

## Acceptance matrix

- Existing TCP framing, partial/coalesced reads, blocked writes, EOF, discovery, connection cancellation and exactly-once disconnect tests pass.
- Intentionally block the UI/main executor while a real loopback connection delivers telemetry. Independent reception, receipt timestamps, connection fault observation and a headless control/freshness consumer must continue; legacy UI callbacks may wait safely.
- Bursts, slow subscribers, buffer overflow and cancellation have bounded memory and documented outcomes. Delayed old-generation frames cannot affect a replacement connection.
- Concurrent senders cannot interleave frames. Cancellation cannot resurrect a connection or replay a partially written frame onto another connection.
- All wire value types preserve exact snapshots and expected ordering through callback and async interfaces. Verify subscriber cancellation/fan-out and lifecycle races.
- Validate Swift 5.5.2 Linux compatibility using a disposable build/test directory on the Pi, plus current Apple package/project builds. Do not overwrite or restart running motor services merely to test the library.
- Build affected signed Mac/iPhone apps. Exercise the independent control path without motion first. Any wheel test uses the matching local permission; no automatic arm, fault clearing or invented calibration.
- Report implementation, automated tests, signed builds, installed runtime, Linux readiness, physical acceptance and GitHub push separately.

## Execution agreements

Work in existing checkouts and current branches; do not create branches/worktrees. Preserve unrelated changes and copied-filesystem mode differences. Stage only owned files/hunks. User authorizes narrow commits and pushes to origin. Hardware is presently available, but this project should make substantial progress using loopback/simulation and non-actuating checks. Coordinate any installation or process restart that could conflict with the parent Rover task's hardware session.

This modernization does not include a new wire protocol, TLS implementation, unrelated dependency replacement, a wholesale Swift 6 migration, new robot behaviors, or a public release/tag without a separate need. Revisit a scope boundary when current code shows it blocks the required outcome, documenting the reason.

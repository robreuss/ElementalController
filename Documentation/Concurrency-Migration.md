# Migrating to independent reception

The transport and decoder are shared by legacy callbacks, callback subscriptions and asynchronous consumers. Async syntax is not a separate transport and does not make a main-thread callback independent.

## What changes

Swift 5.5 is now required. Apple deployment minimums are macOS 12, iOS 15 and tvOS 15; older package manifests and deployment targets must be updated deliberately. The Linux baseline is Swift 5.5.2 on aarch64. A narrow compiler-gated Linux Foundation compatibility bridge marks Data and UUID as Sendable on pre-5.6 compilers: snapshots use Data value/copy-on-write storage and UUID value storage. This does not mark mutable Device or Element objects as Sendable. Existing TCP/UDP peers do not need a protocol upgrade. The upgraded receiver additionally accepts zero-length String/Data frames; older peers may reject those empty values even though the envelope is unchanged. Fixed-width values require their exact byte count.

Main-thread element callbacks retain their `Element` and `Device` identity and the captured value for each ordered frame. Reception no longer waits for those callbacks to complete. Consequently, code that assumed a UI handler would run before the next socket read must move that coordination into application state. Querying `device.isConnected` returns current connection truth, including a disconnection that may have occurred while an earlier UI callback waited. It is not a historical state value for that callback.

Outgoing `device.send(element:)` now propagates TCP write errors. Handle thrown errors; successful local writing is not acknowledgement by the remote application. Immutable sends avoid the application race between mutating a shared `Element` and sending it.

## Move control policy before UI delivery

1. Keep the existing element definitions and attach them before connecting. Install a `Device.observeReceptions` subscription or call `Device.receptions` before the handshake can deliver application frames.
2. Retain the observation token or stream. Give the consumer exclusive ownership of its policy state, or protect the state with a lock, serial executor or actor. A legacy `Element` is mutable and should not cross an isolation boundary.
3. Evaluate the immutable value together with its device ID, generation, sequence and original receipt time. Reject stale input before changing authority or producing an actuator command. Preserve remote source age if the payload provides it; local receipt cannot prove remote freshness.
4. Send immutable values with `send(value:identifier:proto:)` on an independent worker, or await `sendValue(_:identifier:proto:)`. If your policy suspends, recheck generation and authority before committing the result. A reply successfully submitted locally does not prove that the peer applied it.
5. Publish a bounded or coalesced display snapshot to the main actor. UI updates must not own command expiry, ownership renewal or supervision liveness.
6. On disconnection, stream failure, overflow or cancellation, fail closed in the application. Require fresh observations and the application's explicit arming/ownership confirmation before resuming motion. An independent timer must not repeatedly renew an old motion decision.

For a headless known-endpoint client, construct `ServerDevice(serviceName:host:port:displayName:)`, set `device.legacyValueDeliveryEnabled = false`, attach definitions, install a stream/subscription and then connect. This disables mutable incoming value updates and element callbacks so a permanently idle main queue does not fill the legacy adapter. Legacy lifecycle callbacks remain available on main when explicitly installed. On a mixed UI/control device, set `element.legacyValueDeliveryEnabled = false` for only the critical/high-rate elements. Read their values from receptions rather than the disabled legacy mirror. The defaults remain enabled for compatibility.

For UI-only handlers, migration is optional. Keep those handlers small enough to avoid overflowing the bounded legacy adapter. The adapter preserves cross-element update order: only the value belonging to the current ordered callback is applied before it runs. Later arrivals do not prewrite those legacy elements.

## Choose the consumer contract

`observeReceptions(bufferLimit:byteLimit:onTermination:handler:)` gives each subscriber one serial callback worker. Publishing queues snapshots and returns; user code never runs on the socket reader. `onTermination` runs serially with the callback. Overflow removes that subscriber, discards its pending queue and reports `ReceptionError.bufferOverflow`. Cancellation discards queued values; an executing callback may finish. Releasing the token cancels it.

`receptions(bufferLimit:byteLimit:)` returns a `ReceptionStream`, a single-consumer `AsyncSequence`. A new call creates an independent subscriber rather than competing for another subscriber's frames. Calling `next()` concurrently on the same stream is unsupported and throws `ReceptionError.concurrentIteration`. A task cancelled while awaiting `next()` wakes with `CancellationError`. `stream.cancel()` also cancels it; explicitly cancel a retained stream when abandoning a loop. An unused retained stream still has a bounded queue and will terminate on overflow.

There is no silent latest-value drop policy. If a display needs coalescing, consume receptions promptly into a bounded latest-value map and publish that map at a chosen UI cadence. Lifecycle and command consumers should keep ordered semantics and treat overflow as a fault. Count limits and byte limits are independent; variable-sized `Data`/`String` payloads require byte budgeting.

Subscriptions may remain alive across reconnects of the same device. `deviceID` remains stable and `generation` changes when a replacement TCP connection is installed. Incoming frames from retired TCP clients are rejected, and queued legacy callbacks from superseded generations are fenced. Independent callback and async subscribers retain immutable, generation-tagged history rather than silently losing lifecycle or values. Compare each event generation with the current device generation before applying it to current control state. An already running callback may finish, so application operations that cross another queue or suspension must recheck generation before changing current state. Sequence numbers are ordered within the recorded connection generation, not a global clock across devices.

## Connect, send and cancel

A legacy `connect()` starts an attempt and returns. `try await server.connectAsync(timeout:)` starts an attempt and awaits the connection handshake. Install application elements before either call. Do not invoke both for one attempt. Cancellation and timeout retire only the matching attempt; a delayed completion cannot replace or disconnect a newer attempt.

`sendValue` captures the complete frame before submitting its bounded socket work. Writes serialize per connection and target the captured connection, never a replacement. Cancellation before execution sends nothing. Once writing starts, bytes already written cannot be recalled. An incomplete write retires that connection so a partial frame cannot be followed by unrelated frames on the same byte stream. No remaining payload is replayed after reconnect. Application protocols that require acknowledgement or deduplication must encode it explicitly.

`send(element:)` captures the current outgoing payload once for both length and bytes. This prevents a mismatched frame if another producer mutates the element during encoding, but it cannot make a separate `element.value = ...; device.send(element:)` pair atomic between two application producers. Use immutable sends for that case.

## Limits and faults

Configure these values before connecting:

| Limit | Default | Outcome when exceeded |
| --- | --- | --- |
| Independent subscriber event count | 256 | Subscriber terminates with `ReceptionError.bufferOverflow` |
| Independent subscriber retained bytes | 8 MiB | Same subscriber termination |
| Legacy callback event count | 1,024 | Connection retires; `lastConnectionError` records `legacyBufferOverflow` |
| Legacy callback retained bytes | 32 MiB | Same connection retirement |
| Maximum individual TCP payload | 32 MiB | Connection retires before accumulating the advertised payload |

Async outgoing submissions also have a per-device bound of 256 operations and 64 MiB, including the executing write. Exceeding that bound throws `ConnectionDeliveryError.pendingSendOverflow` for that submission without queuing another operation. Cancelling a queued send wakes its awaiting task promptly; its bounded queue slot is reclaimed when the worker drains it.

The subscriber byte count includes event metadata, not only the payload. A new subscription with an undersized budget may overflow on its first event. Raw TCP accumulation is bounded in addition to decoded event queues. Inspect `device.lastConnectionError` when handling a connection fault; its value describes the current generation and can change with reconnect.

Retirement and fault observations do not wait for main-thread callbacks. The legacy disconnect notification still runs on main when main resumes. Discovery and initial service setup can require a platform run loop and an application-handler installation barrier; this is distinct from the established connection control path.

## UDP compatibility boundary

UDP uses the existing one-byte service-assigned device identifier. Local dispatch checks that the current TCP-backed device generation is still active. There is no wire generation nonce, authentication, reliable delivery or ordering across TCP and UDP. The service does not reuse a UDP device identifier within its lifetime; after 254 accepted connections over that Service instance it rejects additional connections instead. This includes reconnects and is a deliberate fail-closed limit of the compatible one-byte identity protocol. A service restart has no on-wire epoch, so a late UDP datagram carrying an identifier reused after a restart cannot be distinguished from a new datagram solely by the compatible envelope. Use TCP for reliable commands and enforce application session IDs/source sequence or expiry where late datagrams matter. The library's local generation fence does not upgrade UDP's protocol guarantees.

## Verification boundary

A loopback test that blocks the main thread demonstrates transport independence and local consumer behavior. It does not demonstrate physical actuator safety, operating-system scheduling bounds, real-world network latency, a signed installed process or a hardware deployment. The [verification report](Concurrency-Verification.md) lists each evidence level separately.

# Concurrency modernization verification

This report records the evidence collected for the modernization. Requirements and intent are in [the implementation plan](Concurrency-Modernization-Plan.md); declared support is not a substitute for a recorded build or runtime result.

## Starting point

The audited checkout was ElementalController `e3235c8772c418c4beb8eb00ee71ad208d8feb8a` on existing `master`. Source confirmed that TCP element handlers synchronously waited for main and that TCP retirement and connector installation were deferred to main. Existing bounded whole-frame writing, nonblocking reads and the setup installation barrier were preserved as contracts.

Baseline command on the development Mac:

```text
swift test --scratch-path /tmp/ec-modernization-baseline
Apple Swift 6.4.4, arm64-apple-macosx27.0.0
9 tests passed, 0 failures
```

The baseline run establishes prior regression behavior; it does not verify the new implementation.

## Evidence ledger

| Level | Result |
| --- | --- |
| Implementation | Implemented immutable typed values, shared bounded subscriptions, independent transport reception and retirement, async connection/send, bounded legacy delivery, and device/element opt-outs for headless or mixed control/UI use. Rover critical consumers use the independent snapshots and original receipt age. |
| Package automated tests | Final-source Apple Swift 6.4.4 on arm64 macOS: 39 tests passed, 0 failures, 3.824 seconds. This includes 20 concurrency/socket tests, 7 delivery-support tests, 3 UDP/service lifecycle tests and 9 existing regressions. Run with `swift test` and a local scratch directory when working from an external volume. |
| Linux compiler/package | Final-source Swift 5.5.2 on the rear aarch64 Pi: all 39 tests passed, 0 failures, 5.387 seconds, using `swift test -j 1` in `/tmp/elemental-concurrency-verification-20261229`. `rover-motors` was active before and after; its running service was not overwritten. The front-specific build session and follow-up SSH checks timed out, so final front runtime/readiness was not verified. |
| Apple app builds | Final-source Debug Mac Catalyst `RoverControlleriPad.app` and Debug generic iOS `RoverVision.app` both built successfully with signing. Both passed `codesign --verify --deep --strict` after the final incremental rebuild. Initial build logs: `/tmp/ec-rover-mac-build.log`, `/tmp/ec-rover-phone-build.log`. |
| Signed installed-process runtime | Not exercised: the app artifacts were built and signature-checked without installing or restarting them. |
| Physical acceptance | Not performed in this modernization: arming, wheel motion and physical control acceptance remain separate from the non-actuating socket/control checks. |
| GitHub delivery | Publication uses the existing ElementalController `master` branch. Exact delivered library and dependent integration revisions, together with origin-reference proof, are recorded in the parent Rover integration verification record. No release or tag is part of this change. |

## Regression coverage

The 39-test modernized suite includes real TCP loopback with a deliberately blocked main thread; immutable snapshots and literal golden payloads for all 17 types; delayed legacy callback identity and per-frame values; per-subscriber count/byte overflow; asynchronous cancellation; concurrent immutable frame sending; old-generation tagged history and application control fencing; late retirement; original receipt age after slow delivery; cancellation after a partial async write; oversized frame-header rejection and malformed numeric payloads. Literal UDP and optional-header envelope bytes are checked as well. Main-blocked 1,500-frame headless and mixed UI/control bursts verify the device/element legacy mirror opt-outs. Real UDP tests send retired, unknown, incomplete and short datagrams before a valid datagram; service shutdown and stopped listener startup are independently exercised. Sender count/byte budgets include in-flight operations; queue tests verify cancellation races and release of drained legacy closures before the queue empties. Existing regressions cover partial/coalesced reads, unresponsive readers and write deadlines, EOF and exactly-once disconnect, setup-before-reading, cancellation, discovery retry scheduling and address selection. The discovery retry fixture deliberately does not start a Bonjour/Avahi backend; it exercises retry generation and cancellation, not live daemon publishing/resolution. Its cleanup avoids stopping a synthetic NetService that was never started, matching the Linux dependency precondition.

## Rover integration evidence

The production SafetyDriveClient was exercised against real ElementalController loopback sockets with the main thread blocked for two seconds and more than 1,024 incoming status frames. The non-actuating peer observed the hard-stop command within the harness's 400 ms acceptance window. This is a socket/control-policy result, not a physical stopping-distance or scheduling guarantee.

The Rover integration verification also recorded 1,141 rate-client checks, 185 onboard-client checks, 54 RoverSafety tests and 74 ArenaCore tests passing. The parent Rover verification record contains the exact commands and dependent commit revisions. These checks preserve the distinction between source/test evidence, signed app artifacts, installed runtime and physical acceptance.

Observed signed build products were `/Users/robreuss/Library/Caches/RoverControlleriPad/DerivedData/Build/Products/Debug-maccatalyst/RoverControlleriPad.app` and `/Users/robreuss/Library/Caches/RoverVision/DerivedData/Build/Products/Debug-iphoneos/RoverVision.app`. A successful signature verification establishes signed build artifacts, not an installed app runtime or physical control test.

All four README application examples, including the known-endpoint/headless client, typechecked against the built package using `swiftc -typecheck -I /tmp/ec-modernization-tests/out/Products/Debug`; they were not executed or used to publish discovery services.

These checks use local sockets and disposable build directories. They make no latency, physical control or installed-service claim.

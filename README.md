# ElementalController

ElementalController is a Swift library for exchanging typed controls and telemetry over TCP and UDP on a local network. One package supplies client, service and Bonjour discovery support. The compact wire format remains compatible with existing ElementalController peers.

Established connections receive and decode frames independently of the main thread. Applications can consume immutable reception snapshots through a callback subscription or an asynchronous sequence. Existing element callbacks still run on the main thread with their original `Element` and `Device` objects.

## Requirements and installation

The package requires Swift 5.5 or newer and builds in Swift 5 language mode; strict Swift 6 concurrency mode is not claimed. Apple deployment minimums are macOS 12, iOS 15 and tvOS 15. The Linux compatibility baseline is Swift 5.5.2 on aarch64. Older Linux Foundation lacks Sendable annotations for Data and UUID; the package supplies a compiler-gated compatibility bridge for those value types only. Mutable Device/Element objects remain outside the concurrency-safe snapshot API. See [verification](Documentation/Concurrency-Verification.md) for the exact toolchains and checks run for this change; a declared platform is not evidence of a device runtime test.

Add the repository with Swift Package Manager. Until a release containing the concurrency APIs is tagged, select the upgraded `master` revision and pin the resolved commit in your application:

```swift
// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "TelemetryClient",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(url: "https://github.com/robreuss/ElementalController.git", .branch("master"))
    ],
    targets: [
        .executableTarget(name: "TelemetryClient", dependencies: ["ElementalController"])
    ]
)
```

Linux service discovery uses NetService and Avahi. Install the development headers supplied by your distribution, for example `sudo apt install libavahi-compat-libdnssd-dev`. Keep an active run loop for Bonjour publishing/discovery and enabled legacy callbacks. Known-endpoint clients can use immutable reception with legacy value delivery disabled, as shown below. Apple applications also need their normal local network privacy and Bonjour service declarations.

## Client with an independent callback

Install element definitions and observations before connecting. Keep the observation token alive; releasing or cancelling it stops that subscriber. Each observer has its own serial worker and bounded queue, so a slow observer does not block socket draining or another observer.

```swift
import ElementalController
import Foundation

let controller = ElementalController()
var statusObservation: ReceptionObservation?
controller.setupForBrowsingAs(deviceNamed: "Telemetry monitor")

controller.browser.events.foundServer.handler = { device in
    _ = device.attachElement(Element(identifier: 1, displayName: "Status",
                                      proto: .tcp, dataType: .String))
    statusObservation = device.observeReceptions(
        bufferLimit: 256,
        onTermination: { error in
            if let error = error { print("Observation ended:", error) }
        }
    ) { reception in
        // This callback does not run on the main thread. Keep application state
        // on this worker or protect it with the application's own isolation.
        if case .value(identifier: 1, value: .string(let status)) = reception.kind {
            print(status, "received", reception.age, "seconds ago")
        }
        if case .disconnected = reception.kind { print("Connection lost") }
    }
    device.connect()
}
controller.browser.browseFor(serviceName: "telemetry")
RunLoop.main.run()
```

Discovery and the initial service handler installation may require the main run loop. Their availability is separate from established TCP/UDP reception and fault observation. A headless program must still provide the run loop required by its discovery/setup API; moving a callback to a worker does not remove Bonjour's platform requirements.

## Asynchronous consumption and sending

`Device.receptions()` creates a single-consumer asynchronous sequence. Each call creates a separate subscriber. Cancel the owning task or call `stream.cancel()` to stop it. Overflow throws `ReceptionError.bufferOverflow`; no value or lifecycle event is silently skipped.

```swift
func monitor(_ device: Device) async {
    let stream = device.receptions(bufferLimit: 256, byteLimit: 8 * 1024 * 1024)
    defer { stream.cancel() }
    do {
        for try await reception in stream {
            if let value = reception.value {
                print(reception.elementIdentifier!, value, reception.age)
            }
        }
    } catch is CancellationError {
        // The consumer was stopped.
    } catch {
        print("Observation failed:", error)
    }
}

func sendStatus(_ device: Device) async throws {
    try await device.sendValue(.string("ready"), identifier: 1)
}
```

For a resolved `ServerDevice`, `try await device.connectAsync()` awaits the connection handshake; its timeout can be configured with `connectAsync(timeout:)`. Install incoming element definitions and subscriptions first. Calling it starts a connection attempt, so do not also call `connect()` for the same attempt. Cancelling a connection attempt cannot resurrect it later.

A headless client with a known endpoint can avoid Bonjour and the legacy value mirror. Set the opt-out before connecting so a permanently idle main queue cannot accumulate one legacy entry per telemetry frame:

```swift
func consumeKnownEndpoint() async throws {
    let device = ServerDevice(serviceName: "telemetry", host: "192.0.2.10", port: 5000)
    device.legacyValueDeliveryEnabled = false
    _ = device.attachElement(Element(identifier: 1, displayName: "Status",
                                      proto: .tcp, dataType: .String))
    let stream = device.receptions()
    defer { stream.cancel(); device.disconnect() }
    try await device.connectAsync()
    for try await reception in stream {
        if let status = reception.value?.stringValue { print(status, reception.age) }
    }
}
```

The opt-out disables mutable incoming value updates and their legacy element callbacks. Independent subscriptions still receive all tagged snapshots. Legacy lifecycle callbacks remain available on main; none are installed by default. For a mixed UI/control device, set `element.legacyValueDeliveryEnabled = false` on only the high-rate critical elements and leave display elements enabled.

`send(value:identifier:proto:)` is the synchronous immutable-value send API. `sendValue(_:identifier:proto:)` captures the frame before dispatching blocking socket work away from the caller's executor. Per-connection writes serialize whole frames. The async sender admits at most 256 outstanding submissions and 64 MiB per device, including its in-flight write; excess submissions throw `ConnectionDeliveryError.pendingSendOverflow`. Successful completion means the local transport accepted the entire frame; it is not a remote application acknowledgement. A write failure or incomplete frame retires that connection, and remaining bytes are never replayed on a replacement. Cancellation cannot promise to retract bytes already written.

## Service and existing callbacks

Legacy callbacks remain useful for UI work. Each captured value is applied immediately before its ordered main-thread callback, preserving object identity and the value of that frame. Configure the service's handler before publishing; it installs application elements before the handshake and before reading incoming frames.

```swift
let controller = ElementalController()
controller.setupForService(serviceName: "telemetry", displayName: "Example service")
controller.service.events.deviceConnected.handler = { _, device in
    let status = device.attachElement(Element(identifier: 1, displayName: "Status",
                                              proto: .tcp, dataType: .String))
    status.handler = { element, _ in
        // Main thread; suitable for updating UI.
        print(element.stringValue ?? "")
    }
}
try controller.service.publish(onPort: 0)
RunLoop.main.run()
```

Existing `device.send(element:)` calls continue to work. Their outgoing payload is captured once for both the length and bytes. Concurrent producers should prefer immutable sends: setting a shared element and sending it are still two separate application operations. Keep element definitions (`identifier`, `dataType`, `proto`) stable after connection setup. Mutable legacy objects are not transferable concurrency-safe snapshots.

For an accepted service-side device, `connectedPeerAddress` reports the actual TCP peer address; it is empty for devices that are not accepted peers. Use it when returning a peer-specific endpoint rather than trusting an address claimed inside an application message. `device.closeConnection()` retires only that device's connection and notifies observers. Closing one accepted peer preserves the listener and other clients; on a `ServerDevice` it uses the existing disconnect path.

## Buffering, ordering and freshness

- Every `Reception` contains an immutable `ElementValue`, stable device ID, connection generation, sequence number, transport and local monotonic receipt time. All 17 wire value types are represented, including float tuples and the 16-component matrix.
- Independent subscriptions default to 256 queued events and 8 MiB of retained event data. Either bound terminates only that subscriber with an explicit error. Account for snapshot metadata as well as payload when choosing a byte limit. Cancellation drops queued work; a callback already running may finish.
- The legacy main-thread adapter defaults to 1,024 events and 32 MiB. Set `device.legacyBufferLimit` and `device.legacyByteLimit` before connecting. Overflow retires the connection and records `ConnectionDeliveryError.legacyBufferOverflow` in `device.lastConnectionError`; applications must recover explicitly.
- TCP payloads default to a 32 MiB maximum, configurable with `device.maximumFramePayloadBytes` before connecting. An oversized advertised frame is rejected before accumulating its payload. Raw TCP accumulation is also bounded. Large images or meshes require a deliberate payload and subscription byte budget.
- TCP frames retain per-connection order. The receiver rejects frames from retired connections and the legacy adapter fences pending callbacks from superseded generations. Independent subscriptions retain tagged history; check the generation before applying a delayed event to current control state and again after work that spans suspension or another queue. A callback already executing at replacement cannot be recalled.
- Receipt time records local reception, not delayed delivery time and not the remote capture time. Use `reception.age` or `receivedAtUptimeNanoseconds` for local freshness checks. Carry any remote observation age separately. UI delivery, a heartbeat or successful sending must never renew a stale motion command by itself.
- UDP is client-to-service, unreliable and connectionless. It has no total order with TCP and supplies no remote acknowledgement. The service accepts at most 254 connections over a single Service instance and then rejects further connections, because UDP device IDs are not reused during that instance. Its local generation checks do not add a generation identifier to the compatible wire format. See the migration guide for this limitation.

If a display only needs the latest value, coalesce explicitly after consuming snapshots. Commands and lifecycle consumers should treat overflow as a fault, reset their local authority and reconnect as required. The library does not arm actuators, establish application ownership or enforce a robot's command expiry.

## Wire format and transport limits

Both endpoints must agree on each element's identifier, type and protocol. Nonnegative signed 8-bit identifiers are for applications; negative identifiers are reserved for system messages. The standard envelope is one identifier byte and four little-endian payload-length bytes. UDP adds one device-identifier byte after the length. Numeric payloads retain the existing little-endian encodings on the supported Apple/aarch64 Linux platforms; strings use UTF-8. Empty String and Data payloads are accepted by the upgraded receiver; older peers may reject those zero-length frames. Fixed-width numeric values still require their exact payload size. The optional legacy header identifier remains supported.

TCP control writes have a 200 ms whole-frame deadline, with a bounded size allowance up to two seconds for large frames. TCP connect attempts have a 1.5 second transport deadline. These are failure bounds, not real-time latency guarantees. Scheduling, network conditions, discovery and application work affect observed latency.

There is no authentication or encryption. Use the library only in a network environment appropriate to that limitation, and enforce authorization, expiry and acknowledgements in the application when required. UDP should not carry reliable commands or large payloads.

## Migration and verification

See [the migration guide](Documentation/Concurrency-Migration.md) for moving a control loop away from UI callbacks, cancellation semantics and compatibility changes. Run `swift test`; when sources are on an external volume, use a scratch directory on the local disk, such as `swift test --scratch-path /tmp/elemental-controller-build`.

The regression suite covers real loopback reception while the main thread is blocked, immutable values and golden wire bytes, bounded slow consumers, asynchronous cancellation, concurrent frame sends, connection generation replacement, startup installation, fragmented/coalesced reads, EOF, blocked writes and discovery recovery. [Verification evidence](Documentation/Concurrency-Verification.md) distinguishes package tests, Apple builds, Linux compatibility and physical acceptance.

ElementalController depends on [BlueSocket](https://github.com/IBM-Swift/BlueSocket) and [NetService](https://github.com/Bouke/NetService).

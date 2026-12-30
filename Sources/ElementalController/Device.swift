//
//  Device.swift
//  ElementalController
//
//  Created by Rob Reuss on 12/6/18.
//  Copyright © 2019 Rob Reuss. All rights reserved.
//

import Foundation
import Socket

public class DeviceEvent {
    var type: DeviceEventTypes.EventType
    
    public typealias DeviceHandler = ((Device) -> Void)?
    public var handler: DeviceHandler?
    
    init(type: DeviceEventTypes.EventType) {
        self.type = type
    }
    
    func executeHandler(device: Device) {
        guard let h = handler, let callback = h else { return }
        device.deliverLegacy(terminal: type == .deviceDisconnected || type == .connectFailed) { callback(device) }
    }
    
    deinit {
        logDebug("DeviceEvent deinitialized")
    }
}

public class DeviceEventTypes {
    public enum EventType {
        case deviceDisconnected
        case connectFailed
        case connected
        case serviceFailedToPublish
        
        private var description: String {
            switch self {
            case .deviceDisconnected: return "Device disconnected"
            case .connectFailed: return "Connect failed"
            case .connected: return "Connected"
            case .serviceFailedToPublish: return "Service failed to publish"
            }
        }
    }
    
    public var deviceDisconnected = DeviceEvent(type: .deviceDisconnected)
    public var connectFailed = DeviceEvent(type: .connectFailed)
    public var connected = DeviceEvent(type: .connected)
    public var serviceFailedToPublish = DeviceEvent(type: .serviceFailedToPublish)
    
    deinit {
        logDebug("DeviceEventTypes deinitialized")
    }
}

public class Device: Hashable, Equatable {
    // Hashable conformance
    let id = UUID()
    public var deviceID: UUID { id }
    let stateLock = NSRecursiveLock()
    private var currentGeneration: UInt64 = 0
    private var receptionSequence: UInt64 = 0
    private var failedGeneration: UInt64?
    private var readyGeneration: UInt64?
    private var connectedState = false
    private var legacyValuesEnabled = true
    /// Configure before connecting. Lifecycle callbacks remain available; incoming
    /// values use immutable subscriptions exclusively when this is false.
    public var legacyValueDeliveryEnabled: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return legacyValuesEnabled }
        set { stateLock.lock(); legacyValuesEnabled = newValue; stateLock.unlock() }
    }
    private var activeClient: TCPClient?
    private var activeConnector: TCPClientConnector?
    private let receptionHub = ReceptionHub()
    private let legacyDelivery = LegacyDelivery()
    private let asyncSender = BoundedTransportSender()
    public var connectionGeneration: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }; return currentGeneration
    }
    public var lastConnectionError: Error? {
        stateLock.lock(); defer { stateLock.unlock() }; return connectionError
    }
    private var connectionError: Error?
    /// Configure before connecting. Oversized advertised frames retire the connection.
    private var framePayloadLimit = 32 * 1024 * 1024
    public var maximumFramePayloadBytes: Int {
        get { stateLock.lock(); defer { stateLock.unlock() }; return framePayloadLimit }
        set { stateLock.lock(); framePayloadLimit = max(0, min(Int(UInt32.max), newValue)); stateLock.unlock() }
    }
    public var legacyBufferLimit: Int {
        get { legacyDelivery.bufferLimit }
        set { legacyDelivery.bufferLimit = max(1, newValue) }
    }
    public var legacyByteLimit: Int {
        get { legacyDelivery.byteLimit }
        set { legacyDelivery.byteLimit = max(1, newValue) }
    }

    public func observeReceptions(bufferLimit: Int = 256, byteLimit: Int = 8 * 1024 * 1024,
                                  onTermination: ((Error?) -> Void)? = nil,
                                  handler: @escaping (Reception) -> Void) -> ReceptionObservation {
        receptionHub.observe(bufferLimit: bufferLimit, byteLimit: byteLimit,
                             onTermination: onTermination, handler: handler)
    }

    public func receptions(bufferLimit: Int = 256, byteLimit: Int = 8 * 1024 * 1024) -> ReceptionStream {
        receptionHub.stream(bufferLimit: bufferLimit, byteLimit: byteLimit)
    }

    func publishReception(_ kind: Reception.Kind, proto: Proto? = nil,
                          receivedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        stateLock.lock(); defer { stateLock.unlock() }
        receptionSequence &+= 1
        receptionHub.publish(Reception(deviceID: id, generation: currentGeneration,
            sequence: receptionSequence, receivedAtUptimeNanoseconds: receivedAt,
            kind: kind, transport: proto == .tcp ? .tcp : proto == .udp ? .udp : .local))
    }

    func deliverLegacy(byteCount: Int = 0, generation: UInt64? = nil, terminal: Bool = false,
                       _ callback: @escaping () -> Void) {
        let capturedGeneration = generation ?? connectionGeneration
        let accepted = legacyDelivery.enqueue(byteCount: byteCount, generation: capturedGeneration, terminal: terminal) { [weak self] in
            guard let self = self, self.connectionGeneration == capturedGeneration else { return }
            callback()
        }
        if !accepted {
            stateLock.lock(); connectionError = ConnectionDeliveryError.legacyBufferOverflow; stateLock.unlock()
            tcpClient?.disconnect()
        }
    }

    func beginGeneration() {
        stateLock.lock(); defer { stateLock.unlock() }
        currentGeneration &+= 1
        receptionSequence = 0
        connectionError = nil
        failedGeneration = nil
        readyGeneration = nil
    }

    func retire(_ client: TCPClient) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard activeClient === client else { return }
        activeClient = nil
        lostConnection()
    }

    /// Local service teardown advances independent lifecycle truth without
    /// changing the legacy API's intentionally silent stopService notifications.
    func localShutdown() {
        stateLock.lock(); defer { stateLock.unlock() }
        let wasActive = activeClient != nil || connectedState
        activeClient?.shutdown(); activeClient = nil
        connectedState = false
        if wasActive { publishReception(.disconnected) }
    }

    func recordConnectionError(_ error: Error) {
        stateLock.lock(); connectionError = error; stateLock.unlock()
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    // Equatable Conformance
    public static func == (lhs: Device, rhs: Device) -> Bool {
        lhs.id == rhs.id
    }
    
    // Uniquely identifies a UDP client for the server so we know who are the
    // message is coming from, and supplies a client with the ID they need to
    // send to the UDP server to identify themselves.
    private var assignedUDPIdentifier: UInt8 = 0
    var udpIdentifier: UInt8 {
        get { stateLock.lock(); defer { stateLock.unlock() }; return assignedUDPIdentifier }
        set { stateLock.lock(); assignedUDPIdentifier = newValue; stateLock.unlock() }
    }
    
    // Both server and client implementions have a TCPClient that
    // provides TCP connectivity...
    var tcpClient: TCPClient? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return activeClient }
        set {
            stateLock.lock(); defer { stateLock.unlock() }
            if let client = newValue, activeClient !== client {
                if client.generation == 0 { beginGeneration() }
                client.generation = currentGeneration
            }
            activeClient = newValue
        }
    }
    
    // Handles the initiation of the connection to the client
    // to the service
    var tcpClientConnector: TCPClientConnector? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return activeConnector }
        set { stateLock.lock(); activeConnector = newValue; stateLock.unlock() }
    }
    
    public var tcpSocketReadBufferSize = 4096 {
        didSet {
            logDebug("TCP socket read buffer size set to: \(tcpSocketReadBufferSize)")
        }
    }
    
    public var udpSocketReadBufferSize = 4096 {
        didSet {
            logDebug("UDP socket read buffer size set to: \(udpSocketReadBufferSize)")
        }
    }
    
    // Each type of network connection has it's own instance of
    // the object that provides processing of messages into elements
    lazy var tcpMessage = Message()
    lazy var udpMessage = Message()
    
    public var remoteServerAddress: String = ""
    public var remoteServerPort: Int = 0
    private var acceptedAddress = ""
    var address: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return acceptedAddress }
        set { stateLock.lock(); acceptedAddress = newValue; stateLock.unlock() }
    }
    /// Actual accepted TCP peer, rather than an address claimed in an application payload.
    /// Empty for a device that is not an accepted service-side peer.
    public var connectedPeerAddress: String { address }

    /// Retire this device's connection and notify independent/legacy observers.
    /// On a service this closes one peer, without stopping the listener or other clients.
    public func closeConnection() {
        if let server = self as? ServerDevice { server.disconnect() }
        else { tcpClient?.disconnect() }
    }
    
    public var events = DeviceEventTypes()
    
    var deviceName: String = "Unknown Device Name"
    private var nameForDisplay: String = ""
    public var displayName: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return nameForDisplay }
        set { stateLock.lock(); nameForDisplay = newValue; stateLock.unlock() }
    }
    public var serviceName: String = ""
    
    public var isConnected: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return connectedState }
        set { stateLock.lock(); connectedState = newValue; stateLock.unlock() }
    }
    public var supportsMotion: Bool = false
    
    private var elements: [Int8: Element] = [:]
    
    init(serviceName: String, displayName: String) {
        self.serviceName = serviceName
        self.displayName = displayName
        deviceName = "Got service device name"
    }
    
    public func send(element: Element) throws {
        switch element.proto {
        case .tcp:
            guard let c = tcpClient else {
                logError("Attempt to send with no TCP client")
                throw ElementSendError.attemptToSendNoTCPClient
            }
            try c.send(element: element)
        case .udp:
            if ElementalController.allowUDPService, self is ServerDevice {
                if self.udpIdentifier == 0 {
                    logError("Attempt to send UDP message with no UDP ID")
                    throw ElementSendError.attemptToSendNoUDPID
                }
                try (self as! ServerDevice).sendUDPElement(element: element)
            } else {
                logError("Attempt to send UDP element when UDP disallowed in ElementalController or attempt to send element with server identity.")
                throw ElementSendError.attemptToDisallowUDP
            }
        }
    }
    
    /// Captures an immutable value and frame before submission. Success means local write completion.
    public func send(value: ElementValue, identifier: Int8, proto: Proto = .tcp) throws {
        let element = Element(identifier: identifier, displayName: "Immutable submission", proto: proto, dataType: value.dataType)
        try element.setValue(value)
        try send(element: element)
    }

    public func sendValue(_ value: ElementValue, identifier: Int8, proto: Proto = .tcp) async throws {
        try Task.checkCancellation()
        let (client, udp, udpID) = captureTransport()
        let element = Element(identifier: identifier, displayName: "Immutable submission", proto: proto, dataType: value.dataType)
        try element.setValue(value)
        let frame = element.encodeAsMessage(udpIdentifier: udpID)
        let operation = AsyncTransportOperation()
        try await withTaskCancellationHandler(handler: { operation.cancel() }, operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                operation.install(continuation)
                let accepted = asyncSender.submit(byteCount: frame.count) {
                    do {
                        try operation.begin()
                        if proto == .tcp {
                            guard let client = client else { throw ElementSendError.attemptToSendNoTCPClient }
                            try client.sendFrame(frame, cancelled: { operation.isCancelled })
                        } else {
                            guard ElementalController.allowUDPService, let udp = udp, udpID != 0 else { throw ElementSendError.attemptToSendNoUDPClient }
                            try udp.sendFrame(frame)
                        }
                        operation.finish()
                    } catch { operation.finish(error) }
                }
                if !accepted { operation.finish(ConnectionDeliveryError.pendingSendOverflow) }
            }
        })
    }

    private func captureTransport() -> (TCPClient?, UDPClient?, UInt8) {
        stateLock.lock(); defer { stateLock.unlock() }
        return (activeClient, (self as? ServerDevice)?.udpClient, udpIdentifier)
    }

    public func attachElement(_ element: Element) -> Element {
        stateLock.lock(); defer { stateLock.unlock() }
        if !ElementalController.allowUDPService, element.proto == .udp {
            preconditionFailure("Attempt to add UDP element but UDP service disallowed in ElementalController")
        } else {
            elements[element.identifier] = element
            logDebug("\(prefixForLogging(serviceName: serviceName, proto: element.proto)) Element added: \(element.displayName) (\(element.dataType))")
            return element
        }
    }
    
    // Public function that enables a user to obtain a reference
    // to a device specific element based on the element ID.
    public func getElementWith(identifier: Int8) -> Element? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let element = elements[identifier] else {
            logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Unable to find element for identifier \(identifier)")
            logError("Make sure you're using a matching element collection on both ends of the connection.")
            return nil
        }
        return element
    }
    
    func connectSuccess(proto: Proto) throws {
        isConnected = true
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) [\(proto)] \(formatDeviceNameForLogging(deviceName: displayName)) Device received connect success")
        
        // Send device name
        let deviceNameElement = attachElement(Element(identifier: SystemElements.deviceName.rawValue, displayName: "Device Name (SYSTEM ELEMENT)", proto: .tcp, dataType: .String))
        deviceNameElement.value = deviceName
        try send(element: deviceNameElement)
    }
    
    func connectFailed(proto: Proto) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard failedGeneration != currentGeneration else { return }
        failedGeneration = currentGeneration
        // Clear other connection here
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) \(proto) \(formatDeviceNameForLogging(deviceName: displayName)) connection failed")
        isConnected = false
        if let server = self as? ServerDevice { server.udpClient?.shutdown(); server.udpClient = nil }
        tcpClientConnector?.cancel(); tcpClientConnector = nil
        publishReception(.connectFailed)
        events.connectFailed.executeHandler(device: self)
    }
    
    func lostConnection() {
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) \(formatDeviceNameForLogging(deviceName: displayName)) Lost TCP connection to client")
        isConnected = false
        publishReception(.disconnected)
        events.deviceDisconnected.executeHandler(device: self)
    }
    
    func processMessageIntoElement(identifier: Int8, valueData: Data, proto: Proto = .tcp,
                                   generation: UInt64? = nil,
                                   receivedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        stateLock.lock(); defer { stateLock.unlock() }
        if let generation = generation, generation != currentGeneration { return }
        if proto == .udp && !connectedState { return }
        guard let element = elements[identifier] else { return }
        let value: ElementValue
        do { value = try ElementValue(dataType: element.dataType, payload: valueData) }
        catch {
            logError("Invalid payload for element \(identifier) (expected \(element.dataType), received \(valueData.count) bytes): \(error)")
            connectionError = error; tcpClient?.disconnect(); return
        }
        if identifier >= 0 {
            publishReception(.value(identifier: identifier, value: value), proto: proto, receivedAt: receivedAt)
            guard legacyValuesEnabled && element.legacyValueDeliveryEnabled else { return }
            // Never expose a later frame through the mutable legacy object. All elements
            // are applied in wire order immediately before their original callback.
            if let callback = element.handler {
                deliverLegacy(byteCount: valueData.count, generation: currentGeneration) { [self] in
                    element.applyReceived(value)
                    callback(element, self)
                }
            } else {
                deliverLegacy(byteCount: valueData.count, generation: currentGeneration) {
                    element.applyReceived(value)
                }
            }
        } else {
            if legacyValuesEnabled && element.legacyValueDeliveryEnabled {
                deliverLegacy(byteCount: valueData.count, generation: currentGeneration) { element.applyReceived(value) }
            }
            switch identifier {
            case SystemElements.udpIdentifier.rawValue:
                guard case .uint8(let identifier) = value else { return }
                udpIdentifier = identifier
                guard readyGeneration != currentGeneration else { return }
                readyGeneration = currentGeneration
                publishReception(.connected, proto: proto, receivedAt: receivedAt)
                events.connected.executeHandler(device: self)
            case SystemElements.deviceName.rawValue:
                guard case .string(let name) = value else { return }
                displayName = name
            case SystemElements.shutdownMessage.rawValue:
                if let server = self as? ServerDevice { server.disconnect() }
                else { tcpClient?.disconnect() }
            default: break
            }
        }
    }

    deinit {
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) \(formatDeviceNameForLogging(deviceName: displayName)) Deinitializing Device")
    }
}

// Service has a collection of these to which it assigns
// UDP IDs
public class ClientDevice: Device {
    var service: Service?
    
    // System elements
    var udpIdentifierElement = Element()
    var deviceNameElement = Element()
    var shutdownMessageElement = Element()
    
    init(service: Service, serviceName: String, displayName: String) {
        super.init(serviceName: serviceName, displayName: displayName)
        self.service = service
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) \(formatDeviceNameForLogging(deviceName: displayName)) Initializing Client Device")
        udpIdentifierElement = attachElement(Element(identifier: SystemElements.udpIdentifier.rawValue, displayName: "UDP identifier (system)", proto: .tcp, dataType: .UInt8))
        deviceNameElement = attachElement(Element(identifier: SystemElements.deviceName.rawValue, displayName: "Device Name (system)", proto: .tcp, dataType: .String))
        shutdownMessageElement = attachElement(Element(identifier: SystemElements.shutdownMessage.rawValue, displayName: "Shutdown Message (system)", proto: .tcp, dataType: .String))
    }
    
    override func lostConnection() {
        super.lostConnection()
        service?.deviceDisconnected(device: self)
    }
}

// Service has two of these, one for TCP and one for UDP
public class ServiceDevice: Device {
    var service: Service?
    
    init(service: Service, serviceName: String, displayName: String) {
        super.init(serviceName: serviceName, displayName: displayName)
        self.service = service
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Initializing Service Device")
    }
    
    func serviceFailedToPublish() {
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Problem initializing servers")
        // Clear other connection here
        isConnected = false
        events.serviceFailedToPublish.executeHandler(device: self)
    }
}

// Client (Browser) has one of these representing the server
// it is connected to
public class ServerDevice: Device {
    // But only the client side has a UDP client (data flows in one
    // direction with UDP)
    private var datagramClient: UDPClient?
    var udpClient: UDPClient? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return datagramClient }
        set { stateLock.lock(); datagramClient = newValue; stateLock.unlock() }
    }
    private var disconnectNotified = false
    
    // System elements
    var udpIdentifierElement = Element()
    var deviceNameElement = Element()
    var shutdownMessageElement = Element()
    
    override init(serviceName: String, displayName: String) {
        super.init(serviceName: serviceName, displayName: displayName)
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Initializing Server Device")
        udpIdentifierElement = attachElement(Element(identifier: SystemElements.udpIdentifier.rawValue, displayName: "UDP Identifier (SYSTEM ELEMENT)", proto: .tcp, dataType: .UInt8))
        deviceNameElement = attachElement(Element(identifier: SystemElements.deviceName.rawValue, displayName: "Device Name (SYSTEM ELEMENT)", proto: .tcp, dataType: .String))
        shutdownMessageElement = attachElement(Element(identifier: SystemElements.shutdownMessage.rawValue, displayName: "Shutdown Message (SYSTEM ELEMENT)", proto: .tcp, dataType: .String))
    }
    
    /// Creates a headless known-endpoint peer without a discovery/main-run-loop step.
    public convenience init(serviceName: String, host: String, port: Int, displayName: String = "") {
        self.init(serviceName: serviceName, displayName: displayName.isEmpty ? serviceName : displayName)
        remoteServerAddress = host
        remoteServerPort = port
    }

    // Used when a client has found a service and wants to connect to it
    public func connect() {
        stateLock.lock(); defer { stateLock.unlock() }
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Connecting to service")
        if tcpClientConnector != nil || tcpClient != nil || isConnected {
            publishReception(.disconnected)
        }
        tcpClientConnector?.cancel()
        udpClient?.shutdown()
        udpIdentifier = 0
        tcpClient?.shutdown()
        tcpClient = nil
        beginGeneration()
        disconnectNotified = false
        isConnected = false
        udpClient = UDPClient(device: self, port: remoteServerPort)
        tcpClientConnector = TCPClientConnector(device: self)
        tcpClientConnector?.connectTo(address: remoteServerAddress, port: remoteServerPort)
    }
    
    // Disconnect from service and cleanup
    public func disconnect() {
        stateLock.lock(); defer { stateLock.unlock() }
        logDebug("\(prefixForLoggingServiceNameUsing(device: self)) Disconnecting from service")
        tcpClientConnector?.cancel()
        udpClient?.shutdown()
        tcpClient?.shutdown()
        tcpClient = nil
        disconnected()  
    }
    
    // When the service goes offline
    public func disconnected() {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !disconnectNotified else { return }
        disconnectNotified = true
        tcpClient?.shutdown()
        tcpClient = nil
        isConnected = false
        tcpClientConnector?.cancel()
        tcpClientConnector = nil
        udpClient?.shutdown()
        udpClient = nil
        publishReception(.disconnected)
        events.deviceDisconnected.executeHandler(device: self)
    }

    override func lostConnection() { disconnected() }

    /// Waits for the protocol handshake, with a bounded deadline. Cancellation retires
    /// only this attempt; it cannot disconnect a subsequent replacement.
    public func connectAsync(timeout: TimeInterval = 5) async throws {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { throw ConnectionDeliveryError.connectionTimeout }
        let waiter = AsyncConnectionWaiter()
        try await withTaskCancellationHandler(handler: { waiter.finish(CancellationError(), retire: true) }, operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiter.install(continuation)
                let observation = observeReceptions(onTermination: { error in
                    waiter.finish(error ?? ConnectionDeliveryError.connectionClosed)
                }) { reception in
                    guard waiter.accepts(reception) else { return }
                    switch reception.kind {
                    case .connected: waiter.finish(nil)
                    case .connectFailed, .disconnected: waiter.finish(ConnectionDeliveryError.connectionClosed)
                    default: break
                    }
                }
                waiter.observation = observation
                DispatchQueue.global(qos: .userInitiated).async {
                    self.stateLock.lock()
                    if !waiter.isFinished {
                        self.connect()
                        if let connector = self.tcpClientConnector,
                           !waiter.installAttempt(device: self, connector: connector) {
                            // Cancellation may win while connect() is creating the attempt.
                            // Only that identity is retired, while the state lock fences replacement.
                            if self.tcpClientConnector === connector { self.disconnect() }
                        }
                    }
                    self.stateLock.unlock()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + max(0.01, timeout)) { [weak waiter] in
                    waiter?.finish(ConnectionDeliveryError.connectionTimeout, retire: true)
                }
            }
        })
    }
    
    func sendUDPElement(element: Element) throws {
        if ElementalController.allowUDPService {
            guard let u =  self.udpClient else {
                logError("Attempt to send UDP message without initialized UDP client")
                throw ElementSendError.attemptToSendNoUDPClient
            }
            try u.sendElement(element: element)
        } else {
            logError("Attempt to send UDP message when UDP is disabled")
            throw ElementSendError.attemptToDisallowUDP
        }
    }
}

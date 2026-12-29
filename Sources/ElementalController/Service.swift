//
//  Service.swift
//  ElementalController
//
//  Created by Rob Reuss on 12/6/18.
//  Copyright © 2019 Rob Reuss. All rights reserved.
//

import Foundation
#if os(Linux)
import NetService
#endif
import Socket

public class ServiceEvent {

    var type: ServiceEventTypes.EventType // For logging purposes
    
    init(type: ServiceEventTypes.EventType) {
        self.type = type
    }
    
    public typealias EventHandler = (ServiceEvent, Device) -> Void
    public var handler: EventHandler?
    
    func executeHandler(device: Device) {
        
        guard let h = handler else { return }
        if type == .deviceConnected {
            // This is the explicit legacy installation barrier, before handshake/read.
            if Thread.isMainThread { h(self, device) }
            else { DispatchQueue.main.sync { h(self, device) } }
        } else {
            device.deliverLegacy(terminal: type == .deviceDisconnected) { h(self, device) }
        }
    }

}

public class ServiceEventTypes {
    
    init() {
        logVerbose("Service event types initialized")
    }
    
    public enum EventType {
        case deviceConnected
        case deviceDisconnected
        case servicePublished
        case serverListening
        case serviceFailedToPublish
        
        private var description: String {
            switch self {
            case .deviceConnected: return "Device Connected"
            case .deviceDisconnected: return "Device Disconnected"
            case .servicePublished: return "Service Published"
            case .serverListening: return "Server Listening"
            case .serviceFailedToPublish: return "Service Failed To Publish"
            }
        }
    }
    
 
    public var deviceConnected = ServiceEvent(type: .deviceConnected)
    public var deviceDisconnected = ServiceEvent(type: .deviceDisconnected)
    public var serviceFailedToPublish = ServiceEvent(type: .serviceFailedToPublish)
    // TODO: Implement these 2
    public var servicePublished = ServiceEvent(type: .servicePublished)
    public var serverListening = ServiceEvent(type: .serverListening)
    
    public typealias ServiceEventHandler = (Service, Device) -> Void

    
}

// This is Master

// TODO: Add a "how this works" to the header area!

protocol ServiceDelegate {
    func startUDPService(onPort: Int) throws
    func sendUDPIdentififerToDevice(device: ClientDevice) throws
    var port: Int { get set }
    func deviceConnected(device: ClientDevice)
    func deviceDisconnected(device: ClientDevice)
    func failedToPublish(proto: Proto)
}

public class Service: ServiceDelegate {

    var udpService: UDPService?
    var tcpService: TCPService?
    var publisher: Publisher?
    
    // Keeps a hash of client devices and their udpIdentifier (and to assign udpIdentifier)
    private let stateLock = NSRecursiveLock()
    private var deviceStorage: [UInt8: ClientDevice] = [:]
    // Never reuse an 8-bit UDP identity within this service instance. Otherwise
    // delayed datagrams from a retired TCP generation could target a new peer.
    private var usedUDPIdentifiers: Set<UInt8> = []
    var devices: [UInt8: ClientDevice] {
        stateLock.lock(); defer { stateLock.unlock() }; return deviceStorage
    }
    
    var tcpServiceDevice: ServiceDevice?
    var udpServiceDevice: ServiceDevice?
    var port: Int = 0
    
    var serviceName: String = ""
    var isPublished: Bool = false
    var displayName: String = ""
    
    private var active = true
    var serviceActive: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return active }
        set { stateLock.lock(); active = newValue; stateLock.unlock() }
    }
    
    public var events: ServiceEventTypes
    
    // TODO: Need to make lock string configurable?
    let deviceIDLockQueue = DispatchQueue(label: "net.simplyformed.deviceIDLockQueue")
    
    init() {
        events = ServiceEventTypes()
    }
    
    func setup(serviceName: String, displayName: String) {
        self.serviceName = serviceName
        self.displayName = displayName
        logDebug("\(formatServiceNameForLogging(serviceName: serviceName)) Setting up TCP and UDP services")
        tcpServiceDevice = ServiceDevice(service: self, serviceName: serviceName, displayName: displayName)
        udpServiceDevice = ServiceDevice(service: self, serviceName: serviceName, displayName: displayName)
    }
    
    public func stopService() {
        stateLock.lock()
        active = false
        let retiringDevices = deviceStorage
        let retiringUDP = udpService, retiringTCP = tcpService, retiringPublisher = publisher
        deviceStorage.removeAll()
        udpService = nil; tcpService = nil; publisher = nil
        stateLock.unlock()
        logDebug("\(formatServiceNameForLogging(serviceName: serviceName)) Shutting down service")
        for device: ClientDevice in retiringDevices.values {
            logDebug("\(formatServiceNameForLogging(serviceName: serviceName)) Device TCP client being shutdown: \(device.displayName)")
            device.shutdownMessageElement.value = "Shutting down services"
            do {
                try device.send(element: (device.shutdownMessageElement))
            } catch {
                logError("Unable to send shutdown message to client because send failed: \(error)")
            }
            // Closing is unconditional: a peer may already have vanished, or
            // its write may fail while the app is returning from suspension.
            device.localShutdown()
        }
        usleep(1000) // Let the shutdown messages get processed
        
        if let udp = retiringUDP {
            udp.shutdown()
        } else {
            logDebug("Attempted to shutdown UDP service but was already shutdown")
        }
        
        if let tcp = retiringTCP {
            tcp.shutdown()
        } else {
            logDebug("Attempted to shutdown TCP service but was already shutdown")
        }
        
        if let pub = retiringPublisher {
            pub.stop()
        } else {
            logDebug("Attempted to shutdown publisher service but was already shutdown")
        }


    }
    
    // Start the TCP service - this will give us an assigned port if passed a zero value
    public func publish(onPort: Int) throws {
        stateLock.lock(); defer { stateLock.unlock() }
        active = true
        tcpService = TCPService(parentServer: self)
        try tcpService!.listenForConnections(onPort: onPort)
    }
    
    func ownsListener(_ listener: TCPService) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return active && tcpService === listener
    }

    // Advertise the TCP service
    func publishTCPServiceAdvertisment(onPort: Int, from listener: TCPService? = nil) {
        #if !os(Linux)
        // Foundation NetService schedules itself on the current run loop.
        // The socket listener calls here from a worker with no running loop.
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                self.publishTCPServiceAdvertisment(onPort: onPort, from: listener)
            }
            return
        }
        #endif
        stateLock.lock(); defer { stateLock.unlock() }
        if let listener = listener, tcpService !== listener { return }
        if active {
            publisher = Publisher(delegate: self)
            publisher!.start(serviceName: serviceName, displayName: displayName, proto: .tcp, onPort: onPort)
        }
    }
    
    // Start up the UDP Service once we have the port (static or dynamic)
    func startUDPService(onPort: Int) throws {
        stateLock.lock(); defer { stateLock.unlock() }
        if active && ElementalController.allowUDPService {
            if udpService == nil {
                udpService = UDPService(service: self)
                try udpService!.listenForConnections(onPort: onPort)
            }
        }
    }
    
    func clientDeviceConnectedOn(socket: Socket) throws {
        guard serviceActive else { socket.close(); return }
        let device = ClientDevice(service: self, serviceName: serviceName, displayName: displayName)
        device.tcpClient = try TCPClient(device: device, socket: socket)
        device.address = socket.remoteHostname
        device.serviceName = serviceName
        device.isConnected = true
        addDevice(device: device)
        guard device.udpIdentifier != 0 else {
            device.tcpClient?.shutdown(); device.tcpClient = nil
            throw ElementSendError.attemptToSendNoUDPID
        }
        // Install application elements before acknowledging or reading the peer.
        // A client may send immediately after its transport connects.
        deviceConnected(device: device)
        guard serviceActive, device.isConnected else { device.tcpClient?.shutdown(); return }
        device.publishReception(.connected, proto: .tcp)
        do {
            try sendUDPIdentififerToDevice(device: device)
            device.tcpClient?.run()
        } catch {
            device.tcpClient?.disconnect()
            throw error
        }
    }
    
    func deviceConnected(device: ClientDevice) {
        logDebug("\(prefixForLoggingServiceNameUsing(device: device)) \(formatDeviceNameForLogging(deviceName: displayName)) Device connected.")
        events.deviceConnected.executeHandler(device: device)
    }
    
    func deviceDisconnected(device: ClientDevice) {
        device.isConnected = false
        logDebug("\(prefixForLoggingServiceNameUsing(device: device)) \(formatDeviceNameForLogging(deviceName: displayName)) Device disconnected.")
        stateLock.lock()
        if deviceStorage[device.udpIdentifier] === device { deviceStorage.removeValue(forKey: device.udpIdentifier) }
        stateLock.unlock()
        events.deviceDisconnected.executeHandler(device: device)
    }
    
    func failedToPublish(proto: Proto) {
        logDebug("\(prefixForLogging(serviceName: serviceName, proto: proto)) Service failed to publish")
        stopService()
        events.serviceFailedToPublish.executeHandler(device: self.udpServiceDevice!)
    }
    
    // Once a device representing the client is created, send the UDP identififer
    func sendUDPIdentififerToDevice(device: ClientDevice) throws {
        logDebug("\(prefixForLoggingServiceNameUsing(device: device)) \(formatDeviceNameForLogging(deviceName: displayName)) Sending UDP identifier: \(device.udpIdentifier)")
        device.udpIdentifierElement.value = device.udpIdentifier
        try device.send(element: device.udpIdentifierElement)
    }
    
    // All devices kept here for use by the UDP Server in
    // identifying messages to services.  Assigns udpIdentifier.
    func addDevice(device: ClientDevice) {
        logDebug("\(prefixForLoggingServiceNameUsing(device: device)) Adding device to collection for UDP identification")
        
        stateLock.lock()
        guard active, let udpID = (UInt8(1)...UInt8(254)).first(where: { !usedUDPIdentifiers.contains($0) }) else {
            stateLock.unlock(); return
        }
        usedUDPIdentifiers.insert(udpID)
        deviceStorage[udpID] = device
        stateLock.unlock()
        // Do not hold the service registry lock while entering Device state.
        device.udpIdentifier = udpID
    }
    
    func getDeviceForUDPIdentififer(udpIdentifier: UInt8) -> ClientDevice? {
        stateLock.lock(); let device = deviceStorage[udpIdentifier]; stateLock.unlock()
        guard let peer = device, peer.isConnected else { return nil }
        return peer
    }
}

class Publisher: NSObject, NetServiceDelegate {
    var udpServiceDevice: ServiceDevice?
    
    var port: Int = 0
    
    var delegate: ServiceDelegate
    var netService: NetService?
    var serviceName: String = ""
    var isPublished = false
    
    init(delegate: ServiceDelegate) {
        self.delegate = delegate
        super.init()
    }
    
    deinit {
        logVerbose("TCP pubishler deinit")
    }
    
    func start(serviceName: String, displayName: String, proto: Proto, onPort: Int) {
        netService = NetService(domain: ElementalController.serviceDomain, type: ElementalController.serviceType(serviceName: serviceName, proto: proto), name: displayName, port: Int32(onPort))
        
        logDebug("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Publishing as type \(ElementalController.serviceType(serviceName: serviceName, proto: .tcp)) on domain \(ElementalController.serviceDomain) port \(netService!.port) with name \"\(displayName)\"")
        netService?.delegate = self
        
        self.serviceName = serviceName
        
        netService?.publish()
    }
    
    public func netServiceDidPublish(_ sender: NetService) {
        logDebug("Service \(serviceName) is now published")
        isPublished = true
    }
    
    func stop() {
        // A registration can still be pending when the app is interrupted.
        // Stopping only after didPublish leaves a ghost advertisement behind.
        logDebug("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Shutting down TCP service publisher")
        netService?.stop(); isPublished = false
    }
    
    public func netServiceWillPublish(_ sender: NetService) {
        logVerbose("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service will publish: \(sender.type)")
    }
    
    public func netServiceWillResolve(_ sender: NetService) {
        logVerbose("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service will resolve: \(sender.type)")
    }
    
    public func netServiceDidResolveAddress(_ sender: NetService) {
        logVerbose("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service did resolve address: \(sender.type)")
    }
    
    public func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        logVerbose("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service did update TXT record: \(sender.type)")
    }
    
    public func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        logError("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service did not publish: \(sender.type): \(errorDict)")
        delegate.failedToPublish(proto: .tcp)
    }
    
    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        logError("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Service did not resolve: \(sender.type)")
    }
    
    public func netServiceDidStop(_ sender: NetService) {
        logDebug("\(prefixForLogging(serviceName: serviceName, proto: .tcp)) Publishing service stopped: \(serviceName)")
    }
}

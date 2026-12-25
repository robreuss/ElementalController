//
//  TCPClient.swift
//  ElementalController
//
//  Created by Rob Reuss on 12/10/18.
//  Copyright © 2019 Rob Reuss. All rights reserved.
//

import Foundation
import Socket

class TCPService {
    var parentService: Service
    var listenerSocket: Socket?
    var isListening: Bool = false
    var continueRunning = true
    let socketLockQueue = DispatchQueue(label: "net.simplyformed.socketLockQueue")
    
    init(parentServer: Service) {
        parentService = parentServer
        logDebug("\(prefixForLogging(serviceName: parentService.serviceName, proto: .tcp)) Initializing TCPServer")
    }
    
    deinit {
        logDebug("\(prefixForLogging(serviceName: parentService.serviceName, proto: .tcp)) Deinit TCPServer, closing socket")
        
        listenerSocket?.close()
    }
    
    func listenForConnections(onPort: Int) throws {
        let queue = DispatchQueue.global(qos: .userInteractive)
        
        queue.async {
            do {
                // Create a socket...
                logVerbose("Setting up IPv6 socket")
                try self.listenerSocket = Socket.create(family: ElementalController.protocolFamily)
                guard let socket = self.listenerSocket else {
                    logDebug("\(prefixForLogging(serviceName: self.parentService.serviceName, proto: .tcp)) Unable to unwrap socket...")
                    (DispatchQueue.main).sync {
                        return
                    }
                    return
                }
                
                try socket.listen(on: onPort)
                
                self.isListening = true
                
                //logDebug("*************************************************************************")
                logDebug("\(prefixForLogging(serviceName: self.parentService.serviceName, proto: .tcp)) TCP service listening on port \(socket.listeningPort)")
                //logDebug("*************************************************************************")

                try self.parentService.startUDPService(onPort: Int(socket.listeningPort))
                sleep(1) // Give UDP a second to startup before we advertise
                self.parentService.publishTCPServiceAdvertisment(onPort: Int(socket.listeningPort))

                
                repeat {

                    do {
                        let newSocket = try socket.acceptClientConnection()

                        try self.parentService.clientDeviceConnectedOn(socket: newSocket)
                    }
                    catch {
                        logDebug("\(prefixForLogging(serviceName: self.parentService.serviceName, proto: .tcp)) Failure accepting client connection: \(error)")
                    }

                    
                } while self.continueRunning
                
            } catch {
                guard let socketError = error as? Socket.Error else { logDebug("\(prefixForLogging(serviceName: self.parentService.serviceName, proto: .tcp)) TCPServer: Unexpected error...")
                    self.isListening = false
                    (DispatchQueue.main).sync {
                        return
                    }
                    return
                }
                
                if self.continueRunning {
                    logDebug("\(prefixForLogging(serviceName: self.parentService.serviceName, proto: .tcp)) TCPServer: Error reported: \(socketError.description)")
                    self.isListening = false
                }
            }
        }
    }
    
    func shutdown() {
        logDebug("\(prefixForLogging(serviceName: parentService.serviceName, proto: .tcp)) Shutting down TCP server listener")
        continueRunning = false
        if let ls = listenerSocket {
            ls.close()
        } else {
            logError("\(prefixForLogging(serviceName: parentService.serviceName, proto: .tcp)) Nil listenerSocket, unable to close")
        }

    }
}

// MARK: -

class TCPClient {
    var device: Device
    var socket: Socket
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let readLock = NSLock()
    private var connectionOpen = false
    private var readerRunning = true
    var connected: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return connectionOpen }
        set { stateLock.lock(); connectionOpen = newValue; stateLock.unlock() }
    }
    var message: Message?
    let elementDataBufferLockQueue = DispatchQueue(label: "elementDataBufferLockQueue")
    var shouldKeepRunning: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return readerRunning }
        set { stateLock.lock(); readerRunning = newValue; stateLock.unlock() }
    }

    init(device: Device, socket: Socket) throws {
        self.device = device
        self.socket = socket
        try socket.setBlocking(mode: false)
        connectionOpen = true
        if !configureLowLatencyTCP(socket) { logError("Could not enable low-latency TCP") }
        self.socket.readBufferSize = device.tcpSocketReadBufferSize
        message = Message()
    }
    
    deinit {
        logDebug("\(prefixForLoggingDevice(device: device)) TCP server shutdown")
    }
    
    func send(element: Element) throws {
        // Snapshot mutable elements before another producer can update them.
        let data = element.encodeAsMessage(udpIdentifier: device.udpIdentifier)
        do { try writeFrame(data) }
        catch {
            disconnect()
            throw error
        }
    }

    private func writeFrame(_ data: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard connected else { throw ElementSendError.attemptToSendNoConnection }
        // Small control frames get 200 ms; large image/file frames get a
        // bounded size allowance, never an unlimited blocking write.
        try writeTCPFrame(data, descriptor: socket.socketfd,
                          timeout: max(0.2, min(2, Double(data.count)/500_000)))
    }

    private func endConnection(notify: Bool) {
        // A writer owns its descriptor until its bounded operation completes.
        writeLock.lock()
        stateLock.lock()
        let wasOpen = connectionOpen
        connectionOpen = false; readerRunning = false
        stateLock.unlock()
        readLock.lock()
        if wasOpen { closeTCPSocket(socket) }
        readLock.unlock()
        writeLock.unlock()
        guard wasOpen && notify else { return }
        DispatchQueue.main.async {
            // A delayed callback from an old socket cannot retire its replacement.
            guard self.device.tcpClient === self else { return }
            self.device.tcpClient = nil
            if let server = self.device as? ServerDevice { server.disconnected() }
            else { self.device.lostConnection() }
        }
    }

    func disconnect() { endConnection(notify: true) }
    func shutdown() { endConnection(notify: false) }

    func run() {
        let descriptor = socket.socketfd
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            var messageDataBuffer = Data()
            do {
                while self.shouldKeepRunning {
                    guard try waitForTCPInput(descriptor) else { continue }
                    let chunk: Data?
                    self.readLock.lock()
                    do {
                        guard self.connected else { self.readLock.unlock(); break }
                        chunk = try readTCPChunk(descriptor, capacity: max(4096, min(65536, self.device.tcpSocketReadBufferSize)))
                    } catch { self.readLock.unlock(); throw error }
                    self.readLock.unlock()
                    guard let data = chunk else { self.disconnect(); break }
                    if data.isEmpty { continue }
                    messageDataBuffer.append(data)
                    while !messageDataBuffer.isEmpty && self.shouldKeepRunning {
                        let (identifier, _, valueData, remainingData) = self.device.tcpMessage.process(data: messageDataBuffer, proto: .tcp, device: self.device)
                        messageDataBuffer = remainingData
                        if identifier == MALFORMED_MESSAGE_IDENTIFIER {
                            self.disconnect(); break
                        }
                        if identifier == MORE_DATA_REQUIRED { break }
                        self.device.processMessageIntoElement(identifier: identifier, valueData: valueData)
                    }
                }
            } catch { self.disconnect() }
        }
    }

}

// MARK: -

protocol TCPClientConnectorDelegate {
    func connectSuccess(proto: Proto)
    func lostConnection()
    func connectFailed(proto: Proto)
    var tcpClient: TCPClient? { get set }
}

class TCPClientConnector {
    static let bufferSize = 4096
    
    var device: ServerDevice?
    var continueRunning = true
    var socket: Socket?
    let socketLockQueue = DispatchQueue(label: "net.simplyformed.socketLockQueue")
    var delegate: TCPClientConnectorDelegate?
    var connection: TCPClient?
    private let attemptLock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { attemptLock.lock(); defer { attemptLock.unlock() }; return cancelled }
    func cancel() { attemptLock.lock(); cancelled = true; attemptLock.unlock() }
    
    init(device: ServerDevice) {
        self.device = device
    }
    
    deinit {
        logDebug("TCP Client deinit")
    }
    
    func send(element: Element) throws {
        try connection?.send(element: element)
    }
    
    var connected: Bool {
        guard let c = connection else {
            logDebug("\(serviceNameForLogging(device: device)) Testing connection for nil, so no connection")
            return false
        }
        return (c.connected)
    }
    
    func connectTo(address: String, port: Int) {
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            do {
                guard !isCancelled else { return }
                let candidate = try Socket.create(family: ElementalController.protocolFamily)
                socket = candidate
                candidate.readBufferSize = device?.tcpSocketReadBufferSize ?? 4096
                do { try candidate.connect(to: address, port: Int32(port), timeout: 1500) }
                catch { candidate.close(); throw error }
                DispatchQueue.main.async {
                    guard !self.isCancelled, let device = self.device,
                          device.tcpClientConnector == nil || device.tcpClientConnector === self else {
                        candidate.close(); return
                    }
                    do {
                        let client = try TCPClient(device: device, socket: candidate)
                        self.connection = client; device.tcpClient = client
                        do {
                            try device.connectSuccess(proto: .tcp)
                            client.run()
                        } catch { client.disconnect() }
                    } catch {
                        candidate.close()
                        device.connectFailed(proto: .tcp)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard !self.isCancelled else { return }
                    if self.device?.tcpClientConnector === self { self.device?.tcpClientConnector = nil }
                    self.device?.connectFailed(proto: .tcp)
                }
            }
        }
    }
}

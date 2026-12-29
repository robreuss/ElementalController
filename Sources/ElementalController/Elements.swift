//
//  Elements.swift
//  ElementalController
//
//  Created by Rob Reuss on 12/6/18.
//  Copyright © 2019 Rob Reuss. All rights reserved.
//

// TODO: Be sure to add to documentation that negative numbers cannot be used
// as element identifiers

import Foundation
import Dispatch

var udpIdentifier: Int32 = 0

enum SystemElements: Int8 {
    case udpIdentifier = -1 // UDP is connectionless so each element message needs to identify the device
    case deviceName = -2 // Client to server because server name is known via zeroconf
    case shutdownMessage = -3 // Client to server because server name is known via zeroconf
}

public enum ElementDataType: Int, Sendable {
    case Int8 = 0
    case UInt8 = 1
    case Int16 = 2
    case UInt16 = 3
    case Int32 = 4
    case UInt32 = 5
    case Int64 = 6
    case UInt64 = 7
    case Float = 8
    case Double = 9
    case String = 10
    case Data = 11
    case Bool = 12
    case Tuple2Float = 13
    case Tuple3Float = 14
    case Tuple4Float = 15
    case Tuple4x4Float = 16
    
    public var description: String {
        switch self {
            
        case .Bool: return "boolValue"
        case .Int8: return "int8Value"
        case .UInt8: return "uint8Value"
        case .Int16: return "int16Value"
        case .UInt16: return "uint16Value"
        case .Int32: return "int32Value"
        case .UInt32: return "uint32Value"
        case .Int64: return "int64Value"
        case .UInt64: return "uint64Value"
        case .Float: return "floatValue"
        case .Double: return "doubleValue"
        case .String: return "stringValue"
        case .Data: return "dataValue"
        case .Tuple2Float: return "Tuple2Float"
        case .Tuple3Float: return "Tuple3Float"
        case .Tuple4Float: return "Tuple4Float"
        case .Tuple4x4Float: return "Tuple4x4Float"
        }
    }
}

// Core data structure class representing a real-world control or sensor, that
// is transmitted as a message by the framework.
public class Element {
    
    private let valueLock = NSLock()
    
    public typealias ElementHandler = ((Element, Device) -> Void)
    public var handler: ElementHandler?
    
    public var identifier: Int8 = 0
    public var displayName: String = ""
    
    // Behind the generic "value" property, we have two different
    // stores for the value in order to avoid race conditions when
    // rapidly reading a value and then re-using the element for a
    // write/send.  A lock is used when writing.
    private var readValue: ElementValue?
    private var writeValue: ElementValue?
    public var proto: Proto = .tcp
    public var useFilter: Bool = false
    /// Configure before connecting. Disable the main-thread value mirror for an
    /// element consumed exclusively through immutable receptions.
    public var legacyValueDeliveryEnabled = true
    public var dataType: ElementDataType = .String
    
    // Used to avoid unwrapping
    public init() {
        self.identifier = 0
        self.displayName = "None"
        self.proto = .tcp
        self.dataType = .Int16
        self.handler = nil
    }
    
    public init(identifier: Int8, displayName: String, proto: Proto, dataType: ElementDataType) {
        self.identifier = identifier
        self.displayName = displayName
        self.proto = proto
        self.dataType = dataType
        self.handler = nil
    }
    
    // Should almost always execute throwing back onto the main thread,
    // but just in case, we test for current execution context.
    func executeHandlers(element: Element, device: Device) {
        guard let h = handler else { return }
        if Thread.isMainThread {
            h(self, device)
        } else {
            (DispatchQueue.main).sync {
                h(self, device)
            }
        }
    }
    
    //public func handler(_ : ElementHandler) {
    //   privateHandler = handler
    //}
    
    
    // MARK: -
    
    func encodeAsMessage(udpIdentifier: UInt8) -> Data {
        
        var identifierAsUInt8: Int8 = Int8(identifier)
        let identifierAsData = Data(bytes: &identifierAsUInt8, count: MemoryLayout<Int8>.size)
        
        let payload = serialize
        var lengthAsUInt32: UInt32 = UInt32(payload.count).littleEndian
        let lengthAsData = Data(bytes: &lengthAsUInt32, count: MemoryLayout<UInt32>.size)
        
        var messageData = Data()
        
        if ElementalController.requireHeaderIdentifier {
            messageData.append(Message.headerIdentifierAsData) // 4 bytes:   indicates the start of an individual message, random 32-bit int
        }
        messageData.append(identifierAsData) // 1 byte:    identifies the type of the element
        
        messageData.append(lengthAsData) // 4 bytes:   length of the message
        
        if proto == .udp {
            var udpIdentifierInt8: UInt8 = UInt8(udpIdentifier)
            let udpIdentifierData = Data(bytes: &udpIdentifierInt8, count: MemoryLayout<UInt8>.size)
            messageData.append(udpIdentifierData) // 2 bytes:  Central this element is destined for
        }
        
        messageData.append(payload)
        
        return messageData
    }
    
    
    // MARK: -
    
    // Properties that provide type-specific versions of the underlying Any typed value
    
    func typeError(usingFunction: String, shouldUseFunction: String) -> String {
        return "Attempt to read value using incorrect type method: using \(usingFunction), should use \(shouldUseFunction)"
    }
    
    public var boolValue: Bool? {
        get {
            if self.dataType == .Bool {
                return value as? Bool
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var int8Value: Int8? {
        get {
            if self.dataType == .Int8 {
                return value as? Int8
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var uint8Value: UInt8? {
        get {
            if self.dataType == .UInt8 {
                return value as? UInt8
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var int16Value: Int16? {
        get {
            if self.dataType == .Int16 {
                return value as? Int16
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var uint16Value: UInt16? {
        get {
            if self.dataType == .UInt16 {
                return value as? UInt16
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var int32Value: Int32? {
        get {
            if self.dataType == .Int32 {
                return value as? Int32
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var uint32Value: UInt32? {
        get {
            if self.dataType == .UInt32 {
                return value as? UInt32
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var int64Value: Int64? {
        get {
            if self.dataType == .Int64 {
                return value as? Int64
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var uint64Value: UInt64? {
        get {
            if self.dataType == .UInt64 {
                return value as? UInt64
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    
    public var floatValue: Float? {
        get {
            if self.dataType == .Float {
                return value as? Float
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var doubleValue: Double? {
        get {
            if self.dataType == .Double {
                return value as? Double
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var stringValue: String? {
        get {
            if self.dataType == .String {
                return value as? String
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var dataValue: Data? {
        get {
            if self.dataType == .Data {
                return value as? Data
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var tuple2Value: (Float, Float)? {
        get {
            if self.dataType == .Tuple2Float {
                return value as? (Float, Float)
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var tuple3Value: (Float, Float, Float)? {
        get {
            if self.dataType == .Tuple3Float {
                return value as? (Float, Float, Float)
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var tuple4Value: (Float, Float, Float, Float)? {
        get {
            if self.dataType == .Tuple4Float {
                return value as? (Float, Float, Float, Float)
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    public var tuple4x4Value: (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)? {
        get {
            if self.dataType == .Tuple4x4Float {
                return value as? (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)
            }
            logError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
            fatalError(typeError(usingFunction: #function, shouldUseFunction: self.dataType.description))
        }
        set {
            value = newValue as Any
        }
    }
    
    // Just a public interface to the underlying value with a type of Any
    public var anyValue: Any? {
        
        return value
        
    }
    
    // Immutable stores are protected independently from UI delivery. Incoming
    // values update only the read store, preserving legacy read/write behavior.
    var value: Any? {
        get { valueLock.lock(); defer { valueLock.unlock() }; return readValue?.anyValue }
        set {
            let captured = ElementValue(any: newValue, dataType: dataType)
            valueLock.lock(); writeValue = captured; readValue = captured; valueLock.unlock()
        }
    }

    /// Captures the currently visible value without sharing mutable Element state.
    public var immutableValue: ElementValue? {
        valueLock.lock(); defer { valueLock.unlock() }; return readValue
    }

    /// Sets an outgoing value with an explicit type check. The frame is captured
    /// by send submission; changing this Element afterward does not change it.
    public func setValue(_ value: ElementValue) throws {
        guard value.dataType == dataType else { throw ReceptionError.typeMismatch }
        valueLock.lock(); writeValue = value; readValue = value; valueLock.unlock()
    }

    internal func snapshotValue() -> ElementValue? {
        valueLock.lock(); defer { valueLock.unlock() }; return writeValue
    }

    internal func applyReceived(_ value: ElementValue) {
        precondition(value.dataType == dataType, "Received value does not match element type")
        valueLock.lock(); readValue = value; valueLock.unlock()
    }

    var serialize: Data {
        get {
            guard let captured = snapshotValue() else {
                preconditionFailure("\(displayName) (\(identifier)) has no outgoing value or the wrong value type")
            }
            return captured.serialized()
        }
        set {
            guard let captured = try? ElementValue(dataType: dataType, payload: newValue) else {
                logError("\(displayName) (\(identifier)) received invalid \(dataType) payload")
                return
            }
            applyReceived(captured)
        }
    }

    // MARK: -
    // MARK: Convert Data to typed values
    
    static func boolValue(data: Data) -> Bool {
        guard case .bool(let value) = try? ElementValue(dataType: .Bool, payload: data) else {
            preconditionFailure("Invalid Bool payload")
        }
        return value
    }

    static func int8Value(data: Data) -> Int8 {
        guard case .int8(let value) = try? ElementValue(dataType: .Int8, payload: data) else {
            preconditionFailure("Invalid Int8 payload")
        }
        return value
    }

    static func uint8Value(data: Data) -> UInt8 {
        guard case .uint8(let value) = try? ElementValue(dataType: .UInt8, payload: data) else {
            preconditionFailure("Invalid UInt8 payload")
        }
        return value
    }

    static func int16Value(data: Data) -> Int16 {
        guard case .int16(let value) = try? ElementValue(dataType: .Int16, payload: data) else {
            preconditionFailure("Invalid Int16 payload")
        }
        return value
    }

    static func uint16Value(data: Data) -> UInt16 {
        guard case .uint16(let value) = try? ElementValue(dataType: .UInt16, payload: data) else {
            preconditionFailure("Invalid UInt16 payload")
        }
        return value
    }

    static func int32Value(data: Data) -> Int32 {
        guard case .int32(let value) = try? ElementValue(dataType: .Int32, payload: data) else {
            preconditionFailure("Invalid Int32 payload")
        }
        return value
    }

    static func uint32Value(data: Data) -> UInt32 {
        guard case .uint32(let value) = try? ElementValue(dataType: .UInt32, payload: data) else {
            preconditionFailure("Invalid UInt32 payload")
        }
        return value
    }

    static func int64Value(data: Data) -> Int64 {
        guard case .int64(let value) = try? ElementValue(dataType: .Int64, payload: data) else {
            preconditionFailure("Invalid Int64 payload")
        }
        return value
    }

    static func uint64Value(data: Data) -> UInt64 {
        guard case .uint64(let value) = try? ElementValue(dataType: .UInt64, payload: data) else {
            preconditionFailure("Invalid UInt64 payload")
        }
        return value
    }

    static func floatValue(data: Data) -> Float {
        guard case .float(let value) = try? ElementValue(dataType: .Float, payload: data) else {
            preconditionFailure("Invalid Float payload")
        }
        return value
    }

    static func doubleValue(data: Data) -> Double {
        guard case .double(let value) = try? ElementValue(dataType: .Double, payload: data) else {
            preconditionFailure("Invalid Double payload")
        }
        return value
    }

    static func tuple2Value(data: Data) -> (Float, Float) {
        guard case .tuple2(let v0, let v1) = try? ElementValue(dataType: .Tuple2Float, payload: data) else {
            preconditionFailure("Invalid Tuple2Float payload")
        }
        return (v0, v1)
    }

    static func tuple3Value(data: Data) -> (Float, Float, Float) {
        guard case .tuple3(let v0, let v1, let v2) = try? ElementValue(dataType: .Tuple3Float, payload: data) else {
            preconditionFailure("Invalid Tuple3Float payload")
        }
        return (v0, v1, v2)
    }

    static func tuple4Value(data: Data) -> (Float, Float, Float, Float) {
        guard case .tuple4(let v0, let v1, let v2, let v3) = try? ElementValue(dataType: .Tuple4Float, payload: data) else {
            preconditionFailure("Invalid Tuple4Float payload")
        }
        return (v0, v1, v2, v3)
    }

    static func tuple4x4Value(data: Data) -> (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float, Float) {
        guard case .tuple4x4(let v0, let v1, let v2, let v3, let v4, let v5, let v6, let v7, let v8, let v9, let v10, let v11, let v12, let v13, let v14, let v15) = try? ElementValue(dataType: .Tuple4x4Float, payload: data) else {
            preconditionFailure("Invalid Tuple4x4Float payload")
        }
        return (v0, v1, v2, v3, v4, v5, v6, v7, v8, v9, v10, v11, v12, v13, v14, v15)
    }

}

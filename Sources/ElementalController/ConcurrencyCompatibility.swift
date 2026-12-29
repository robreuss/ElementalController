import Foundation

// Swift 5.5's Linux Foundation predates the Sendable annotations on these
// Foundation value types. Match the audited value semantics of the later SDKs
// without making any Element, Device, socket, subscription, or mutable owner
// unchecked Sendable. This shim disappears on newer compilers and Apple SDKs.
#if os(Linux) && compiler(<5.6)
// Data owns a copy-on-write byte buffer. Reception captures a value copy and
// exposes no shared mutable storage; normal mutations detach the writer's copy.
// As with Foundation's own conformance, unsafe external mutation of storage
// supplied through bytesNoCopy is outside the value-semantics contract.
extension Data: @unchecked Sendable {}

// UUID is a value containing exactly sixteen UUID bytes with no reference-owned
// mutable state. Copies do not share a mutable identity object.
extension UUID: @unchecked Sendable {}
#endif

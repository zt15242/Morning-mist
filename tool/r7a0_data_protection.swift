// macOS R7a-0 round 2: swift tool/r7a0_data_protection.swift
// No fallback. Only access a fresh, successfully inserted probe item.
import Foundation
import Security

struct Failure: Error {
    let operation: String
    let status: OSStatus
}

func requireSuccess(_ status: OSStatus, _ operation: String) throws {
    if status != errSecSuccess { throw Failure(operation: operation, status: status) }
}

struct Observation: Equatable {
    let reference: Data
    let modified: Date
    let bytes: Data
}

func probe() throws {
    let match: [String: Any] = [
        kSecUseDataProtectionKeychain as String: true,
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.baocode.r7a0.dp.\(UUID().uuidString)",
        kSecAttrAccount as String: UUID().uuidString,
        kSecAttrSynchronizable as String: false
    ]
    let a = Data(UUID().uuidString.utf8)
    let b = Data(UUID().uuidString.utf8)
    func insert() throws {
        var attributes = match
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = a
        try requireSuccess(SecItemAdd(attributes as CFDictionary, nil), "insert scratch item")
    }
    func read() throws -> Observation {
        var query = match
        query[kSecReturnAttributes as String] = true
        query[kSecReturnPersistentRef as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        try requireSuccess(SecItemCopyMatching(query as CFDictionary, &raw), "read scratch item")
        guard let fields = raw as? [String: Any],
              let ref = fields[kSecValuePersistentRef as String] as? Data,
              let time = fields[kSecAttrModificationDate as String] as? Date,
              let data = fields[kSecValueData as String] as? Data else {
            throw Failure(operation: "missing snapshot fields", status: errSecDecode)
        }
        return Observation(reference: ref, modified: time, bytes: data)
    }
    func update(_ bytes: Data) throws {
        let fields = [kSecValueData as String: bytes]
        try requireSuccess(SecItemUpdate(match as CFDictionary, fields as CFDictionary), "update scratch item")
    }
    try insert()
    var ownsItem = true
    defer {
        if ownsItem {
            let status = SecItemDelete(match as CFDictionary)
            print("scratch cleanup status=\(status)")
            if status != errSecSuccess { exit(2) }
        }
    }
    let first = try read()
    let stable = try read()
    guard first == stable, stable.bytes == a else {
        throw Failure(operation: "unstable initial read", status: errSecDecode)
    }
    var missed = 0
    for _ in 0..<12 {
        let old = try read()
        try update(b)
        let other = try read()
        try update(a)
        let current = try read()
        guard other.bytes == b, current.bytes == a else {
            throw Failure(operation: "failed update", status: errSecDecode)
        }
        if current == old { missed += 1 }
    }
    let before = try read()
    try requireSuccess(SecItemDelete(match as CFDictionary), "remove scratch item")
    ownsItem = false
    do {
        _ = try read()
        throw Failure(operation: "deleted item visible", status: errSecDecode)
    } catch let error as Failure where error.status == errSecItemNotFound { }
    try insert()
    ownsItem = true
    let after = try read()
    print("data protection: missed ABA=\(missed)/12; new reference=\(before.reference != after.reference)")
    if missed != 0 || before.reference == after.reference {
        throw Failure(operation: "ambiguous continuity", status: errSecDecode)
    }
}

do {
    try probe()
} catch let error as Failure {
    print("BLOCK: \(error.operation); OSStatus=\(error.status); missingEntitlement=\(error.status == errSecMissingEntitlement)")
    exit(1)
} catch {
    print("BLOCK: unexpected probe failure")
    exit(1)
}

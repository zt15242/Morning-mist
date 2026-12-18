// R7a-0: swift -suppress-warnings tool/r7a0_keychain.swift
// Only the private scratch keychain is locked. Never lock the login keychain.
import Foundation
import Security

struct ProbeError: Error {
    let operation: String
    let status: OSStatus
}

func check(_ code: OSStatus, _ operation: String) throws {
    if code != errSecSuccess { throw ProbeError(operation: operation, status: code) }
}

struct Snapshot: Equatable {
    let identity: Data
    let modified: Date
    let value: Data
}

func exercise(_ store: SecKeychain) throws {
    let match: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "dev.baocode.r7a0.\(UUID().uuidString)",
        kSecAttrAccount as String: "synthetic-only"
    ]
    var query = match
    query[kSecMatchSearchList as String] = [store]
    let a = Data(UUID().uuidString.utf8)
    let b = Data(UUID().uuidString.utf8)
    func add() throws {
        var insert = match
        insert[kSecUseKeychain as String] = store
        insert[kSecValueData as String] = a
        try check(SecItemAdd(insert as CFDictionary, nil), "add")
    }
    func read() throws -> Snapshot {
        var q = query
        q[kSecReturnAttributes as String] = true
        q[kSecReturnPersistentRef as String] = true
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var raw: CFTypeRef?
        try check(SecItemCopyMatching(q as CFDictionary, &raw), "read")
        guard let attrs = raw as? [String: Any],
              let identity = attrs[kSecValuePersistentRef as String] as? Data,
              let modified = attrs[kSecAttrModificationDate as String] as? Date,
              let value = attrs[kSecValueData as String] as? Data else {
            throw ProbeError(operation: "incomplete snapshot", status: errSecDecode)
        }
        return Snapshot(identity: identity, modified: modified, value: value)
    }
    func replace(_ data: Data) throws {
        let update = [kSecValueData as String: data]
        try check(SecItemUpdate(query as CFDictionary, update as CFDictionary), "update")
    }
    try add()
    let initial = try read()
    let stable = try read()
    guard initial == stable, initial.value == a else {
        throw ProbeError(operation: "unstable read", status: errSecDecode)
    }
    var missed = 0
    var sameTime = 0
    for _ in 0..<12 {
        let before = try read()
        try replace(b)
        let changed = try read()
        if before.modified == changed.modified { sameTime += 1 }
        guard changed.value == b, changed != before else {
            throw ProbeError(operation: "undetected change", status: errSecDecode)
        }
        try replace(a)
        let restored = try read()
        if before == restored { missed += 1 }
    }
    print("file-keychain: stable=true changes=12 equalModificationDate=\(sameTime) undetectedABA=\(missed)/12")
    let last = try read()
    try check(SecItemDelete(query as CFDictionary), "delete synthetic item")
    do {
        _ = try read()
        throw ProbeError(operation: "deleted item still readable", status: errSecDecode)
    } catch let e as ProbeError where e.status == errSecItemNotFound { }
    try add()
    let rebuilt = try read()
    print("same name + same data: identityChanged=\(last.identity != rebuilt.identity) snapshotChanged=\(last != rebuilt)")
    try check(SecKeychainLock(store), "lock scratch")
    do {
        _ = try read()
        print("BLOCK: locked read succeeded")
    } catch let e as ProbeError {
        print("locked read denied: OSStatus=\(e.status)")
    }
}

func run() throws {
    try check(SecKeychainSetUserInteractionAllowed(false), "disable prompts in probe")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r7a0-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("scratch.keychain").path
    let secret = UUID().uuidString
    var ref: SecKeychain?
    let status = secret.withCString { pw in
        SecKeychainCreate(path, UInt32(secret.utf8.count), pw, false, nil, &ref)
    }
    try check(status, "create scratch")
    guard let store = ref else { throw ProbeError(operation: "missing store", status: errSecNotAvailable) }
    defer { print("scratch removal OSStatus=\(SecKeychainDelete(store))") }
    try exercise(store)
}

do { try run() } catch {
    print("BLOCK: \(error)")
    exit(1)
}

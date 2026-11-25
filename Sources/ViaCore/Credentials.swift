import Foundation
import Security

public struct KeychainError: LocalizedError {
    public let status: OSStatus
    public var errorDescription: String? {
        "Couldn’t access Keychain. \(SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status).")"
    }
}

public struct Credentials: Sendable {
    public let service: String

    public init(service: String = "com.quiddance.via.password") { self.service = service }

    public func password(for id: UUID) throws -> String? {
        var query = key(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8)
        else { throw KeychainError(status: errSecDecode) }
        return password
    }

    public func save(_ password: String, for id: UUID) throws {
        _ = try OpenConnect.passwordInput(password)
        let values = [kSecValueData as String: Data(password.utf8)]
        var item = key(id)
        item.merge(values) { _, new in new }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(key(id) as CFDictionary, values as CFDictionary))
        } else {
            try check(status)
        }
    }

    public func remove(for id: UUID) throws {
        let status = SecItemDelete(key(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func key(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw KeychainError(status: status) }
    }
}

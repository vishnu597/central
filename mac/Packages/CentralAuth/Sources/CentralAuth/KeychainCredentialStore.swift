import Foundation
import Security

/// A distinct service should be used per provider/application environment.
public actor KeychainCredentialStore: CredentialStore {
    private let service: String
    private let accessGroup: String?

    public init(service: String, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func query(accountID: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service,
                                  kSecAttrAccount as String: accountID,
                                  kSecAttrSynchronizable as String: false]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    public func load(accountID: String) throws -> OAuthCredential? {
        var query = query(accountID: accountID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw OAuthError.keychain(status) }
        guard let data = value as? Data else { throw OAuthError.invalidTokenResponse }
        return try JSONDecoder().decode(OAuthCredential.self, from: data)
    }

    public func save(_ credential: OAuthCredential, accountID: String) throws {
        let data = try JSONEncoder().encode(credential)
        let query = query(accountID: accountID)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw OAuthError.keychain(added) }
        } else if status != errSecSuccess { throw OAuthError.keychain(status) }
    }

    public func delete(accountID: String) throws {
        let status = SecItemDelete(query(accountID: accountID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw OAuthError.keychain(status) }
    }
}

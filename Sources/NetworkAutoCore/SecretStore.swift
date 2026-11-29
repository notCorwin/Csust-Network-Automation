import Foundation
import Security

public protocol SecretStore: Sendable {
    func loadPassword() throws -> String?
    func savePassword(_ password: String) throws
}

public enum SecretStoreError: Error, LocalizedError, Equatable {
    case keychainFailure(OSStatus, String), encodingFailure
    public var errorDescription: String? {
        switch self {
        case .keychainFailure(let s, let m): "钥匙串读写失败（\(s)）：\(m)"
        case .encodingFailure: "密码编码格式无效。"
        }
    }
}

public final class KeychainSecretStore: SecretStore, Sendable {
    private let service: String, account: String
    public init(service: String = AppConstants.bundleIdentifier, account: String = "campus-password") {
        self.service = service; self.account = account
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func loadPassword() throws -> String? {
        var q = baseQuery; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychainFailure(status, describe(status)) }
        guard let data = item as? Data, let pw = String(data: data, encoding: .utf8) else { throw SecretStoreError.encodingFailure }
        return pw
    }

    public func savePassword(_ password: String) throws {
        guard let data = password.data(using: .utf8) else { throw SecretStoreError.encodingFailure }
        let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        var status = SecItemUpdate(baseQuery as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var q = baseQuery.merging(attrs) { _, n in n }; q[kSecAttrLabel as String] = AppConstants.displayName
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError.keychainFailure(status, describe(status)) }
    }

    private func describe(_ status: OSStatus) -> String {
        switch status {
        case errSecAuthFailed, errSecUserCanceled: "未授权访问钥匙串（请使用固定代码签名证书重新编译并在系统弹窗中选择“始终允许”）"
        case errSecInteractionNotAllowed: "钥匙串当前已锁定，无法交互授权"
        default: (SecCopyErrorMessageString(status, nil) as String?) ?? "未知错误"
        }
    }
}

final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var password: String?
    init(password: String? = nil) { self.password = password }
    func loadPassword() throws -> String? { lock.withLock { password } }
    func savePassword(_ password: String) throws { lock.withLock { self.password = password } }
}

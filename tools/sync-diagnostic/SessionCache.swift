import Foundation
import Security

struct SavedServiceSession: Codable {
    let region: String
    let secret: Data
    let cookies: String
}

enum SessionCacheError: Error {
    case keychain(OSStatus), invalidSession

    var label: String {
        switch self {
        case .keychain(let status): return "本机会话钥匙串操作失败（\(status)）"
        case .invalidSession: return "本机保存的运动健康会话格式无效"
        }
    }
}

struct SessionCache {
    let service: String

    init(service: String = "com.healthmi.readonlydiagnostic.service-session") {
        self.service = service
    }

    private func query(_ region: MiRegion) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: region.rawValue]
    }

    func load(region: MiRegion) throws -> SavedServiceSession? {
        var request = query(region)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SessionCacheError.keychain(status) }
        guard let data = result as? Data,
              let saved = try? JSONDecoder().decode(SavedServiceSession.self, from: data),
              saved.region == region.rawValue, !saved.secret.isEmpty, !saved.cookies.isEmpty
        else { throw SessionCacheError.invalidSession }
        return saved
    }

    func save(_ saved: SavedServiceSession, region: MiRegion) throws {
        guard saved.region == region.rawValue, !saved.secret.isEmpty, !saved.cookies.isEmpty else {
            throw SessionCacheError.invalidSession
        }
        let data = try JSONEncoder().encode(saved)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query(region) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let request = query(region).merging(attributes) { _, new in new }
            let added = SecItemAdd(request as CFDictionary, nil)
            guard added == errSecSuccess else { throw SessionCacheError.keychain(added) }
        } else if status != errSecSuccess {
            throw SessionCacheError.keychain(status)
        }
    }

    func remove(region: MiRegion) throws {
        let status = SecItemDelete(query(region) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SessionCacheError.keychain(status)
        }
    }
}

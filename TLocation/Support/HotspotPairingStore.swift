//
//  HotspotPairingStore.swift
//  TLocation
//

import Foundation
import Security

/// iPad 端持有的發送端配對憑證（256-bit TLS-PSK）。
struct HotspotPairingCredential: Equatable, Codable {
    let keyID: String
    let pskData: Data
    let deviceName: String

    /// 解析 iPhone 發送端產生的 `tlocation://pair?v=1&id=...&psk=...&name=...` 配對字串。
    static func parse(pairingURLString: String) -> HotspotPairingCredential? {
        let trimmed = pairingURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "tlocation",
              url.host?.lowercased() == "pair",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }

        func value(_ name: String) -> String? {
            items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
        }

        guard value("v") == "1",
              let keyID = value("id"), !keyID.isEmpty,
              let pskText = value("psk"),
              let pskData = base64URLDecode(pskText),
              pskData.count == 32 else {
            return nil
        }

        let name = value("name")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return HotspotPairingCredential(
            keyID: keyID,
            pskData: pskData,
            deviceName: (name?.isEmpty == false) ? name! : "iPhone"
        )
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

/// 以 Keychain 保存與管理發送端 256-bit 配對金鑰。
enum HotspotPairingStore {
    private static let service = "vn.truongkma.tlocation.hotspot-psk"
    private static let account = "paired-sender-v1"

    static func load() -> HotspotPairingCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let credential = try? JSONDecoder().decode(HotspotPairingCredential.self, from: data),
              credential.pskData.count == 32 else {
            return nil
        }
        return credential
    }

    @discardableResult
    static func save(_ credential: HotspotPairingCredential) -> Bool {
        delete()
        guard let encoded = try? JSONEncoder().encode(credential) else { return false }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let ok = SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        if ok {
            NotificationCenter.default.post(name: .hotspotPairingDidChange, object: nil)
        }
        return ok
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        NotificationCenter.default.post(name: .hotspotPairingDidChange, object: nil)
    }
}

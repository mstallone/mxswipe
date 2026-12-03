import CryptoKit
import Foundation
import Network
import Security

struct GesturePairing: Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable { case sender, receiver }

    let role: Role
    let code: UUID

    private static var keychainItem: [String: Any] {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.mattstallone.mxmasterinput"
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "\(bundleID).relay",
                kSecAttrAccount as String: "Universal Control"]
    }

    static func load() throws -> Self? {
        var query = keychainItem
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            let defaults = UserDefaults.standard
            guard let role = defaults.string(forKey: "relayRole").flatMap(Role.init),
                  let code = defaults.string(forKey: "relayCode").flatMap(UUID.init(uuidString:)) else {
                clearPairingPreferences()
                return nil
            }
            let pairing = Self(role: role, code: code)
            try save(pairing)
            return pairing
        }
        try check(status)
        guard let data = result as? Data else { throw CocoaError(.coderReadCorrupt) }
        let pairing = try JSONDecoder().decode(Self.self, from: data)
        clearPairingPreferences()
        return pairing
    }

    static func save(_ pairing: Self?) throws {
        var item = keychainItem
        if let pairing {
            let data = try JSONEncoder().encode(pairing)
            let status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                item[kSecValueData as String] = data
                try check(SecItemAdd(item as CFDictionary, nil))
            } else {
                try check(status)
            }
            clearPairingPreferences()
        } else {
            clearPairingPreferences()
            let status = SecItemDelete(item as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    private static func clearPairingPreferences() {
        UserDefaults.standard.removeObject(forKey: "relayCode")
        UserDefaults.standard.removeObject(forKey: "relayRole")
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static let serviceType = "_mxswipe._tcp"
    private var secret: Data { Data(code.uuidString.utf8) }

    /// Bonjour service name derived from the shared pairing code.
    var serviceName: String {
        "MXSwipe-" + SHA256.hash(data: secret).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static let wheelProtocol = "mxswipe-wheel-v1"

    static func supportsWheel(_ metadata: sec_protocol_metadata_t) -> Bool {
        guard let name = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return false }
        defer { free(UnsafeMutableRawPointer(mutating: name)) }
        return String(cString: name) == wheelProtocol
    }

    static let cipher = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!

    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let key = secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("MXSwipe panel v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, Self.cipher)
        sec_protocol_options_add_tls_application_protocol(options, Self.wheelProtocol)
        sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 3
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        tcp.connectionDropTime = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }
}

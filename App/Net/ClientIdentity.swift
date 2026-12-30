import Foundation
import Security

/// This phone's certificate and private key. The PC remembers the certificate when you pair,
/// and the phone proves who it is with the key from then on.
///
/// Both live in the keychain, on this device only. The key is never written anywhere else.
struct ClientIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let certificate: SecCertificate
    let certificatePEM: String
    let privateKeyPEM: String

    enum Problem: LocalizedError {
        case keychain(OSStatus)
        case generation

        var errorDescription: String? {
            switch self {
            case .keychain(let status): "Couldn't use the keychain (error \(status))."
            case .generation: "Couldn't create this phone's security key."
            }
        }
    }

    private static let label = "Nearside client"
    private static let keyTag = Data("nearside.client.key".utf8)
    private static let loader = Loader()

    /// Loads the identity, creating it the first time. Creating one takes a second or two.
    static func load() async throws -> ClientIdentity { try await loader.load() }

    private actor Loader {
        private var cached: ClientIdentity?

        func load() throws -> ClientIdentity {
            if let cached { return cached }
            let found = try ClientIdentity.stored() ?? ClientIdentity.create()
            cached = found
            return found
        }
    }

    private static func stored() throws -> ClientIdentity? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity,
            kSecAttrLabel: label,
            kSecAttrApplicationTag: keyTag,
            kSecReturnRef: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecIdentityGetTypeID() else {
            throw Problem.keychain(status)
        }
        let identity = result as! SecIdentity

        var certificate: SecCertificate?
        var key: SecKey?
        try check(SecIdentityCopyCertificate(identity, &certificate))
        try check(SecIdentityCopyPrivateKey(identity, &key))
        guard let certificate, let key, let bareKey = SecKeyCopyExternalRepresentation(key, nil) as Data? else {
            throw Problem.keychain(errSecDecode)
        }
        return ClientIdentity(
            identity: identity,
            certificate: certificate,
            certificatePEM: KeyFormat.pem(SecCertificateCopyData(certificate) as Data, label: "CERTIFICATE"),
            privateKeyPEM: KeyFormat.pem(bareKey, label: "RSA PRIVATE KEY"))
    }

    private static func create() throws -> ClientIdentity {
        // The library's defaults are RSA 4096 and a 20-year certificate.
        guard let pair = LiGenerateClientKeyPair(nil) else { throw Problem.generation }
        defer { LiFreeClientKeyPair(pair) }

        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let certificateDER = KeyFormat.der(String(cString: pair.pointee.clientCertPem)),
              let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let keyDER = KeyFormat.der(String(cString: pair.pointee.clientKeyPem)).flatMap(KeyFormat.bareRSAKey),
              let key = SecKeyCreateWithData(keyDER as CFData, attributes as CFDictionary, nil) else {
            throw Problem.generation
        }

        // Clear leftovers from an attempt that was interrupted halfway.
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: label] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: keyTag] as CFDictionary)
        try check(SecItemAdd([
            kSecValueRef: certificate,
            kSecAttrLabel: label,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as CFDictionary, nil))
        try check(SecItemAdd([
            kSecValueRef: key,
            kSecAttrLabel: label,
            kSecAttrApplicationTag: keyTag,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as CFDictionary, nil))
        guard let saved = try stored() else { throw Problem.keychain(errSecItemNotFound) }
        return saved
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw Problem.keychain(status) }
    }
}

import Foundation

/// Introduces this phone to a PC. You type the PIN on the PC, and each side learns the other's certificate.
///
/// The PIN has four digits because the PC's software requires it. Someone who is already intercepting the
/// connection at that moment could work it out, so pairing should happen on a trusted network. Afterwards
/// every connection is checked against the certificate, which can't be guessed.
/// The cryptography is done by the connection library.
enum Pairing {
    enum Problem: LocalizedError {
        case wrongPIN, busy, refused, failed

        var errorDescription: String? {
            switch self {
            case .wrongPIN: "The PIN didn't match. Try again."
            case .busy: "Another device is pairing with this PC. Try again in a minute."
            case .refused: "The PC didn't accept the pairing."
            case .failed: "Pairing didn't finish. Check that the PC is still on, then try again."
            }
        }
    }

    static func makePIN() -> String? {
        guard let pin = LiGeneratePairingPin() else { return nil }
        defer { LiFreePairingPin(pin) }
        return String(cString: pin)
    }

    /// Returns the PC's certificate, which every later connection must match.
    static func pair(address: HostAddress, info: HostInfo, pin: String, identity: ClientIdentity) async throws -> Data {
        guard let context = makeContext(pin: pin, appVersion: info.appVersion, identity: identity) else { throw Problem.failed }
        defer { LiFreePairingContext(context) }

        var reply: Data?
        var certificate: Data?
        while true {
            var next: PHTTP_REQUEST_DATA?
            let status = (reply ?? Data()).withUnsafeBytes { bytes in
                LiNextPairingStep(context, &next, reply == nil ? nil : bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
            guard status == LI_PS_SEND_REQ, let next else {
                switch status {
                case LI_PS_OK:
                    guard let certificate else { throw Problem.failed }
                    return certificate
                case LI_PS_INCORRECT_PIN: throw Problem.wrongPIN
                case LI_PS_ALREADY_IN_PROGRESS: throw Problem.busy
                case LI_PS_SERVER_ERROR: throw Problem.refused
                default: throw Problem.failed
                }
            }

            let request = Step(next.pointee)
            LiFreeHttpRequestData(next)
            if let pem = request.certificatePEM { certificate = KeyFormat.der(pem) }
            // On failure the library is told there was no reply, and it tidies up on the PC.
            reply = try? await send(request, address: address, info: info, certificate: certificate, identity: identity)
            if let sent = reply, sent.isEmpty { reply = nil }
        }
    }

    private struct Step {
        let path: String
        let query: String?
        let https: Bool
        let certificatePEM: String?
        let timeout: TimeInterval

        init(_ request: HTTP_REQUEST_DATA) {
            path = String(cString: request.path)
            query = request.query.map { String(cString: $0) }
            https = request.useHttps
            certificatePEM = request.unverifiedCertPem.map { String(cString: $0) }
            // Zero means the PC is waiting for someone to type the PIN.
            timeout = request.timeoutMs == 0 ? 180 : Double(request.timeoutMs) / 1000
        }
    }

    private static func send(_ step: Step, address: HostAddress, info: HostInfo, certificate: Data?,
                             identity: ClientIdentity) async throws -> Data {
        let connection = HostConnection(
            address: address, httpsPort: info.httpsPort, certificate: step.https ? certificate : nil, identity: identity)
        return try await connection.fetch(step.path, query: step.query, https: step.https, timeout: step.timeout, limit: 256 << 10)
    }

    private static func makeContext(pin: String, appVersion: String, identity: ClientIdentity) -> PPAIRING_CONTEXT? {
        pin.withCString { pin in
            identity.certificatePEM.withCString { certificate in
                identity.privateKeyPEM.withCString { key in
                    HostConnection.deviceID.withCString { deviceID in
                        appVersion.withCString { version in
                            // The library copies all of this.
                            var config = PAIRING_CONFIG()
                            config.pin = pin
                            config.clientCertPem = certificate
                            config.clientKeyPem = key
                            config.uniqueId = deviceID
                            config.appVersion = version
                            return "Nearside".withCString { name in
                                config.clientDeviceName = name
                                return LiAllocatePairingContext(&config)
                            }
                        }
                    }
                }
            }
        }
    }
}

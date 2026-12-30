import Foundation

/// The query that asks the PC to start or resume a stream.
public struct LaunchRequest: Sendable {
    public var appID: Int
    public var mode: StreamMode
    public var hdr: Bool
    public var playSoundOnPC: Bool
    /// Encrypts input, and everything else the PC supports encrypting. New for every session.
    public var sessionKey: [UInt8]
    public var sessionKeyID: Int32
    public var controllerMask: Int
    public var surroundInfo: Int

    public init(appID: Int, mode: StreamMode, hdr: Bool, playSoundOnPC: Bool, sessionKey: [UInt8],
                sessionKeyID: Int32, controllerMask: Int, surroundInfo: Int) {
        self.appID = appID
        self.mode = mode
        self.hdr = hdr
        self.playSoundOnPC = playSoundOnPC
        self.sessionKey = sessionKey
        self.sessionKeyID = sessionKeyID
        self.controllerMask = controllerMask
        self.surroundInfo = surroundInfo
    }

    public func query(deviceID: String, extra: String) -> String {
        var items: [(String, String)] = [
            ("uniqueid", deviceID),
            ("appid", String(appID)),
            ("mode", "\(mode.width)x\(mode.height)x\(mode.fps)"),
            ("additionalStates", "1"),
            ("sops", "0"),
            ("rikey", sessionKey.map { String(format: "%02x", $0) }.joined()),
            ("rikeyid", String(sessionKeyID)),
        ]
        if hdr {
            items += [
                ("hdrMode", "1"),
                ("clientHdrCapVersion", "0"),
                ("clientHdrCapSupportedFlagsInUint32", "0"),
                ("clientHdrCapMetaDataId", "NV_STATIC_METADATA_TYPE_1"),
                ("clientHdrCapDisplayData", "0x0x0x0x0x0x0x0x0x0x0"),
            ]
        }
        items += [
            ("localAudioPlayMode", playSoundOnPC ? "1" : "0"),
            ("surroundAudioInfo", String(surroundInfo)),
            ("remoteControllersBitmap", String(controllerMask)),
            ("gcmap", String(controllerMask)),
            ("gcpersist", "0"),
        ]
        return items.map { "\($0.0)=\($0.1)" }.joined(separator: "&") + extra
    }
}

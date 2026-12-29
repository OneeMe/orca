import CryptoKit
import Foundation
import OrcaProtocol
import _Clibsodium

public enum DeviceCredential: Codable, Equatable, Sendable {
    case token(String)
    case key(deviceId: String, secret: Data)

    var rpcFields: [String: JSON] {
        if case let .token(token) = self { return ["deviceToken": .string(token)] }
        return [:]
    }
}

public struct DeviceKey: Sendable {
    private let key: Curve25519.Signing.PrivateKey

    public init() { key = Curve25519.Signing.PrivateKey() }
    public init(secret: Data) throws { key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret) }
    public var secret: Data { key.rawRepresentation }
    public var publicKeyB64: String { key.publicKey.rawRepresentation.base64EncodedString() }

    public func proof(_ purpose: String, transcriptHash: Data) throws -> String {
        guard transcriptHash.count == 32 else { throw OrcaError.malformed("Invalid device proof transcript.") }
        return try key.signature(for: Data("orca-device-proof/v1\0\(purpose)\0".utf8) + transcriptHash)
            .base64EncodedString()
    }
}

enum SodiumBox {
    private static let initialized = sodium_init() >= 0

    static func random(_ count: Int) throws -> Data {
        guard initialized else { throw OrcaError.incompatible("libsodium initialization failed.") }
        var bytes = [UInt8](repeating: 0, count: count)
        randombytes_buf(&bytes, count)
        return Data(bytes)
    }

    static func shared(secret: Data, peer: Data) throws -> Data {
        guard initialized, secret.count == 32, peer.count == 32 else {
            throw OrcaError.malformed("Invalid X25519 key.")
        }
        var output = [UInt8](repeating: 0, count: 32)
        guard crypto_box_beforenm(&output, Array(peer), Array(secret)) == 0 else {
            throw OrcaError.malformed("Invalid host key.")
        }
        return Data(output)
    }

    static func seal(_ plaintext: Data, nonce: Data, key: Data) throws -> Data {
        var output = [UInt8](repeating: 0, count: plaintext.count + 16)
        guard crypto_secretbox_easy(&output, Array(plaintext), UInt64(plaintext.count), Array(nonce), Array(key)) == 0 else {
            throw OrcaError.malformed("Failed to seal encrypted frame.")
        }
        return Data(output)
    }

    static func open(_ ciphertext: Data, nonce: Data, key: Data) throws -> Data {
        guard ciphertext.count > 16 else { throw OrcaError.malformed("Truncated encrypted frame.") }
        var output = [UInt8](repeating: 0, count: ciphertext.count - 16)
        guard crypto_secretbox_open_easy(&output, Array(ciphertext), UInt64(ciphertext.count), Array(nonce), Array(key)) == 0 else {
            throw OrcaError.malformed("Encrypted frame authentication failed.")
        }
        return Data(output)
    }
}

struct KeySchedule {
    let mobileKey: Data
    let desktopKey: Data
    let sessionID: Data
    let transcriptHash: Data

    init(shared: Data, transcript: Data, clientNonce: Data, desktopNonce: Data) {
        transcriptHash = Data(SHA256.hash(data: transcript))
        let salt = Data(SHA256.hash(data: Data("orca-mobile-e2ee/v2/salt\0".utf8) + clientNonce + desktopNonce))
        let info = Data("orca-mobile-e2ee/v2/session\0".utf8) + transcriptHash
        let expanded = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared), salt: salt, info: info, outputByteCount: 96
        ).withUnsafeBytes { Data($0) }
        mobileKey = Data(expanded[0..<32])
        desktopKey = Data(expanded[32..<64])
        sessionID = Data(expanded[64..<96])
    }
}

struct EncryptedFrames {
    let schedule: KeySchedule
    var outgoing: UInt64 = 0
    var incoming: UInt64 = 0
    var isResponder = false

    mutating func seal(_ payload: Data, binary: Bool) throws -> Data {
        guard outgoing < UInt64.max else { throw OrcaError.disconnected }
        let direction: UInt8 = isResponder ? 1 : 0
        let address = address(direction: direction, binary: binary, counter: outgoing)
        let key = isResponder ? schedule.desktopKey : schedule.mobileKey
        let ciphertext = try SodiumBox.seal(address.header + payload, nonce: address.nonce, key: key)
        outgoing += 1
        return address.nonce + ciphertext
    }

    mutating func open(_ frame: Data, binary: Bool) throws -> Data {
        let direction: UInt8 = isResponder ? 0 : 1
        let address = address(direction: direction, binary: binary, counter: incoming)
        guard incoming < UInt64.max, frame.count >= 82, frame.prefix(24) == address.nonce else {
            throw OrcaError.malformed("Invalid encrypted frame sequence.")
        }
        let key = isResponder ? schedule.mobileKey : schedule.desktopKey
        let plaintext = try SodiumBox.open(Data(frame.dropFirst(24)), nonce: address.nonce, key: key)
        guard plaintext.prefix(42) == address.header else { throw OrcaError.malformed("Invalid frame header.") }
        incoming += 1
        return Data(plaintext.dropFirst(42))
    }

    private func address(direction: UInt8, binary: Bool, counter: UInt64) -> (nonce: Data, header: Data) {
        let role: UInt8 = binary ? 1 : 0
        let sequence = bytes(counter)
        return (schedule.sessionID.prefix(12) + Data([2, direction, role, 0]) + sequence,
                schedule.sessionID + Data([direction, role]) + sequence)
    }
}

struct ClientHandshake {
    let pinnedKey: Data
    let privateKey: Curve25519.KeyAgreement.PrivateKey
    let nonce: Data
    let transport: String
    let relayHostID: String?

    init(pinnedKey: Data, relayHostID: String? = nil,
         privateKey: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws {
        guard pinnedKey.count == 32 else { throw OrcaError.malformed("Invalid host key.") }
        self.pinnedKey = pinnedKey
        self.relayHostID = relayHostID
        self.transport = relayHostID == nil ? "direct" : "relay"
        self.privateKey = privateKey
        self.nonce = try nonce ?? SodiumBox.random(32)
    }

    var context: JSON {
        var fields: [String: JSON] = [
            "protocol": .string("orca-mobile-e2ee"), "initiator": .string("mobile"),
            "responder": .string("desktop"), "transport": .string(transport)
        ]
        if let relayHostID { fields["relayHostId"] = .string(relayHostID) }
        return .object(fields)
    }

    var hello: JSON {
        .object([
            "type": .string("e2ee_hello"), "v": .integer(2), "context": context,
            "clientPublicKeyB64": .string(privateKey.publicKey.rawRepresentation.base64EncodedString()),
            "clientNonceB64": .string(nonce.base64EncodedString()),
            "capabilities": .object(["framing": .array([.integer(2)]), "payloadKinds": .array(kinds)])
        ])
    }

    func accept(_ ready: JSON) throws -> EncryptedFrames {
        guard Set(ready.object?.keys.map { $0 } ?? []) == [
            "type", "v", "context", "clientNonceB64", "desktopPublicKeyB64", "desktopNonceB64", "selection"
        ], ready["type"] == .string("e2ee_ready"), ready["v"] == .integer(2),
              ready["context"] == context, ready["clientNonceB64"] == .string(nonce.base64EncodedString()),
              ready["selection"] == .object(["framing": .integer(2), "payloadKinds": .array(kinds)]),
              let encodedNonce = ready["desktopNonceB64"].string,
              let desktopNonce = Data(base64Encoded: encodedNonce), desktopNonce.count == 32,
              desktopNonce.base64EncodedString() == encodedNonce else {
            throw OrcaError.incompatible("The host did not negotiate Orca E2EE v2.")
        }
        guard ready["desktopPublicKeyB64"] == .string(pinnedKey.base64EncodedString()) else {
            throw OrcaError.malformed("The host key differs from the pairing offer.")
        }
        let transcript = Self.transcript(clientPublic: privateKey.publicKey.rawRepresentation, clientNonce: nonce,
                                        desktopPublic: pinnedKey, desktopNonce: desktopNonce,
                                        transport: transport, relayHostID: relayHostID)
        let shared = try SodiumBox.shared(secret: privateKey.rawRepresentation, peer: pinnedKey)
        return EncryptedFrames(schedule: KeySchedule(shared: shared, transcript: transcript,
                                                     clientNonce: nonce, desktopNonce: desktopNonce))
    }

    static func transcript(clientPublic: Data, clientNonce: Data, desktopPublic: Data, desktopNonce: Data,
                           transport: String, relayHostID: String?) -> Data {
        let payloadKinds = bytes(UInt32(2)) + lengthPrefixed(Data("text".utf8)) + lengthPrefixed(Data("binary".utf8))
        func context(_ side: String) -> [(String, Data)] {
            [
                ("\(side).context.protocol", Data("orca-mobile-e2ee".utf8)),
                ("\(side).context.initiator", Data("mobile".utf8)),
                ("\(side).context.responder", Data("desktop".utf8)),
                ("\(side).context.transport", Data(transport.utf8)),
                ("\(side).context.relay-host-id", Data((relayHostID ?? "").utf8))
            ]
        }
        let mobile: [(String, Data)] = [
            ("domain", Data("orca-mobile-e2ee/v2/transcript".utf8)),
            ("mobile-to-desktop.type", Data("e2ee_hello".utf8)),
            ("mobile-to-desktop.version", bytes(UInt32(2))),
            ("mobile-to-desktop.client-public-key", clientPublic),
            ("mobile-to-desktop.client-nonce", clientNonce),
            ("mobile-to-desktop.capabilities.framing", bytes(UInt32(1)) + bytes(UInt32(2))),
            ("mobile-to-desktop.capabilities.payload-kinds", payloadKinds)
        ]
        let desktop: [(String, Data)] = [
            ("desktop-to-mobile.type", Data("e2ee_ready".utf8)),
            ("desktop-to-mobile.version", bytes(UInt32(2))),
            ("desktop-to-mobile.desktop-public-key", desktopPublic),
            ("desktop-to-mobile.client-nonce-echo", clientNonce),
            ("desktop-to-mobile.desktop-nonce", desktopNonce),
            ("desktop-to-mobile.selection.framing", bytes(UInt32(2))),
            ("desktop-to-mobile.selection.payload-kinds", payloadKinds)
        ]
        return (mobile + context("mobile-to-desktop") + desktop + context("desktop-to-mobile"))
            .reduce(into: Data()) { $0 += lengthPrefixed(Data($1.0.utf8)) + lengthPrefixed($1.1) }
    }

    private var kinds: [JSON] { [.string("text"), .string("binary")] }
}

private func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

private func lengthPrefixed(_ data: Data) -> Data { bytes(UInt32(data.count)) + data }

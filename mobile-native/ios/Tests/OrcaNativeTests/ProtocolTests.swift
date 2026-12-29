import CryptoKit
import Foundation
import Testing
@testable import OrcaProtocol
@testable import OrcaTransport
@testable import OrcaCore

@Test func parsesDirectAndRelayPairingOffer() throws {
    let key = Data(repeating: 3, count: 32)
    let token = Data(repeating: 7, count: 32).orcaBase64URL
    let hostID = Data(SHA256.hash(data: key).prefix(12)).orcaBase64URL
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let offer: [String: JSON] = [
        "v": .integer(2), "endpoint": .string("http://192.168.4.5:6768"),
        "deviceToken": .string("test-ticket"), "publicKeyB64": .string(key.base64EncodedString()),
        "scope": .string("mobile"), "pairedDeviceId": .string("demo"),
        "hostDescriptor": .object(["machineName": .string("Fixture")])
    ]
    let direct = try PairingOffer.parse(JSON.object(offer).data().orcaBase64URL, now: now)
    #expect(direct.directURL?.absoluteString == "ws://192.168.4.5:6768")
    #expect(direct.pairedDeviceId == "demo")

    let relay: JSON = .object([
        "v": .integer(1), "directorUrl": .string("https://director.example"),
        "cellUrl": .string("https://cell.example"), "assignmentEpoch": .integer(3),
        "relayHostId": .string(hostID), "inviteToken": .string(token),
        "inviteExpiresAt": .integer(1_800_000_030_000), "e2eeFraming": .integer(2)
    ])
    var combined = offer
    combined["relay"] = relay
    let url = "orca://pair?code=" + (try JSON.object(combined).data().orcaBase64URL)
    let scanned = try PairingOffer.parse(url, now: now)
    #expect(scanned.relay?.endpoint.relayHostId == hostID)
    #expect(try scanned.relay?.endpoint.webSocketURL().absoluteString == "wss://cell.example/v1/connect/\(hostID)")
    #expect(throws: OrcaError.self) { try PairingOffer.parse(url, now: now.addingTimeInterval(31)) }
    #expect(throws: OrcaError.self) { try PairingOffer.parse(url.replacingOccurrences(of: "://pair", with: "://pairing"), now: now) }
    combined["publicKeyB64"] = .string(Data(repeating: 4, count: 32).base64EncodedString())
    #expect(throws: OrcaError.self) { try PairingOffer.parse(JSON.object(combined).data().orcaBase64URL, now: now) }
}

@Test func matchesUpstreamV2TranscriptAndKeySchedule() throws {
    let transcript = ClientHandshake.transcript(
        clientPublic: Data(repeating: 1, count: 32), clientNonce: Data(repeating: 2, count: 32),
        desktopPublic: Data(repeating: 3, count: 32), desktopNonce: Data(repeating: 4, count: 32),
        transport: "relay", relayHostID: "AbCdEf0123_-xyZ9"
    )
    let keys = KeySchedule(shared: Data(repeating: 5, count: 32), transcript: transcript,
                           clientNonce: Data(repeating: 2, count: 32), desktopNonce: Data(repeating: 4, count: 32))
    #expect(transcript.count == 1347)
    #expect(hex(keys.transcriptHash) == "ca6385f8bbf64a223fdd59587bfb67e2373891ce9e6d85ab41df8b7a20a168e3")
    #expect(hex(keys.mobileKey) == "df17ff534df77fd3a30999f4e6200c8fcedefbb15d369301ca62c3cdfea9559a")
    #expect(hex(keys.desktopKey) == "71365fcf8212a6d63caf909ee28de3c8f689682ef298a374136055e0ab1cde4a")
    #expect(hex(keys.sessionID) == "339ae1f2bdff63481857d2813c2f19dd1f5aa4824705d5e5daeb25dae7b9196e")
}

@Test func authenticatesPinnedHandshakeAndRejectsWrongKeyAndReplay() throws {
    let desktop = Curve25519.KeyAgreement.PrivateKey()
    let handshake = try ClientHandshake(pinnedKey: desktop.publicKey.rawRepresentation)
    let ready: JSON = .object([
        "type": .string("e2ee_ready"), "v": .integer(2), "context": handshake.context,
        "desktopPublicKeyB64": .string(desktop.publicKey.rawRepresentation.base64EncodedString()),
        "clientNonceB64": handshake.hello["clientNonceB64"],
        "desktopNonceB64": .string(Data(repeating: 9, count: 32).base64EncodedString()),
        "selection": .object(["framing": .integer(2), "payloadKinds": .array([.string("text"), .string("binary")])])
    ])
    var mobile = try handshake.accept(ready)
    var server = EncryptedFrames(schedule: mobile.schedule, isResponder: true)
    let response = try server.seal(Data("authenticated".utf8), binary: false)
    #expect(throws: OrcaError.self) { try mobile.open(response, binary: true) }
    #expect(try mobile.open(response, binary: false) == Data("authenticated".utf8))
    #expect(throws: OrcaError.self) { try mobile.open(response, binary: false) }
    let next = try server.seal(Data([0, 1, 2]), binary: true)
    var corrupted = next
    corrupted[corrupted.count - 1] ^= 1
    #expect(throws: OrcaError.self) { try mobile.open(corrupted, binary: true) }
    #expect(try mobile.open(next, binary: true) == Data([0, 1, 2]))

    var switched = try #require(ready.object)
    switched["desktopPublicKeyB64"] = .string(handshake.privateKey.publicKey.rawRepresentation.base64EncodedString())
    #expect(throws: OrcaError.self) { try handshake.accept(.object(switched)) }
    let device = DeviceKey()
    let signingKey = try Curve25519.Signing.PublicKey(rawRepresentation: #require(Data(base64Encoded: device.publicKeyB64)))
    let auth = try device.proof("auth", transcriptHash: mobile.schedule.transcriptHash)
    let signature = try #require(Data(base64Encoded: auth))
    #expect(signingKey.isValidSignature(signature, for: Data("orca-device-proof/v1\0auth\0".utf8) + mobile.schedule.transcriptHash))
    #expect(!signingKey.isValidSignature(signature, for: Data("orca-device-proof/v1\0register\0".utf8) + mobile.schedule.transcriptHash))
}

@Test func sendsCanonicalAgentMutationAndUsesOwnerDecisionFence() throws {
    let digest = try AgentWire.mutation(method: "agentSession.send", sessionID: "test-session", fence: 4,
                                        operationID: "1800000000000-00112233445566778899aabbccddeeff",
                                        fields: AgentWire.sendFields("hello / 你好 \n"))
    #expect(digest["envelope"]["payloadFingerprint"].string == "ddf07a6907d662d19178269acb7747c68f20aef5ed8ee4ab9daa65254524fc51")
    #expect(digest["envelope"]["expectedRuntimeFence"].int == 4)

    let item = try #require(Item(.object([
        "uid": .string("item-1"), "title": .string("Choose"), "status": .string("needs_you"),
        "question": .object(["eventId": .string("e41"), "decisions": .array([.object([
            "question": .string("Continue?"), "replies": .array([.object(["label": .string("Yes")])])
        ])])])
    ])))
    let capabilities: Set<String> = ["bots.item-comment-question-id.v1", "bots.item-comment-request-id.v1"]
    #expect(try item.answerParams(index: 0, capabilities: capabilities) == .object([
        "item": .string("item-1"), "text": .string("Yes"),
        "questionId": .string("e41"), "requestId": .string("needs-you:e41:0")
    ]))
    #expect(throws: OrcaError.self) { try item.answerParams(index: 0, capabilities: []) }
}

@Test func journalReconcilesDuplicateBatchesAndExplicitResets() {
    var projection = JournalProjection()
    #expect(projection.apply(snapshot("e1", 2, [row("tool", 1, 2)]), sessionID: "session") == .applied)
    let update = batch("e1", 3, [row("tool", 2, 3), row("message", 1, 3)])
    #expect(projection.apply(update, sessionID: "session") == .applied)
    #expect(projection.apply(update, sessionID: "session") == .applied)
    #expect(projection.items.count == 2)
    #expect(projection.items.first { $0.id == "tool" }?.revision == 2)
    let liveText: JSON = .object([
        "itemId": .string("message"), "revision": .integer(1), "sequence": .integer(3),
        "body": .object(["kind": .string("message"), "blocks": .array([.object(["text": .string("partial reply")])])])
    ])
    #expect(projection.apply(batch("e1", 3, [liveText]), sessionID: "session") == .applied)
    #expect(projection.items.first { $0.id == "message" }?.body["blocks"].array?.first?["text"] == .string("partial reply"))
    #expect(projection.apply(batch("e1", 2, [row("tool", 1, 2)]), sessionID: "session") == .ignored)
    #expect(projection.apply(batch("e2", 1, []), sessionID: "session") == .needsSnapshot)
    #expect(projection.apply(snapshot("e2", 1, [], type: "reset"), sessionID: "session") == .applied)
    #expect(projection.items.isEmpty)
    #expect(projection.cursor?.epoch == "e2")
}

private func row(_ id: String, _ revision: Int, _ sequence: Int) -> JSON {
    .object(["itemId": .string(id), "revision": .integer(revision), "sequence": .integer(sequence),
             "body": .object(["kind": .string("status"), "text": .string("working")])])
}

private func cursor(_ epoch: String, _ sequence: Int) -> JSON {
    .object(["epoch": .string(epoch), "sequence": .integer(sequence)])
}

private func snapshot(_ epoch: String, _ sequence: Int, _ rows: [JSON], type: String = "snapshot") -> JSON {
    .object(["type": .string(type), "sessionId": .string("session"), "fence": .integer(1),
             "page": .object(["sessionId": .string("session"), "items": .array(rows), "liveCursor": cursor(epoch, sequence)])])
}

private func batch(_ epoch: String, _ sequence: Int, _ rows: [JSON]) -> JSON {
    .object(["type": .string("batch"), "sessionId": .string("session"),
             "batch": .object(["items": .array(rows), "removedItemIds": .array([]), "cursor": cursor(epoch, sequence)])])
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

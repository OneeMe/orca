import Foundation
import Testing
@testable import OrcaCore
import OrcaProtocol
@testable import OrcaTransport

private func route(_ value: String) throws -> NotificationRoute {
    let url = try #require(URL(string: value))
    return try #require(NotificationRoute(url: url))
}

@Test func notificationLinksRequireUniqueHostHintsAndDecodeAnApprovalDestination() throws {
    let decoded = try route("orca://approval/approve-7?host=server-a&session=session-1&bot=builder&workspace=repo%3A%3A%2Ftmp%2Fproject")
    #expect(decoded.host == .pairedID("server-a"))
    #expect(decoded.destination == .session("session-1", bot: "builder", approval: "approve-7"))
    #expect(decoded.workspace == "repo::/tmp/project")
    #expect(try route("orca://bot/builder?botItem=3").destination == .item("3", bot: "builder"))
    #expect(try route("orca://terminal/term_4?host=b&executionHost=runtime%3Aserver").executionHost == "runtime:server")
    for invalid in ["https://orca/approval/7", "orca://bot/a?host=one&host=two",
                    "orca://approval/one?host=b", "orca://terminal/term_4?executionHost=ssh:other",
                    "orca://bot/a?botItem=abc", "orca://bot/a?host=%0Ahost"] {
        #expect(NotificationRoute(url: try #require(URL(string: invalid))) == nil)
    }
}

@Test func APNsRoutesByKeyFingerprintAndDeclinesDismissesAndAmbiguousPairs() throws {
    let key = Data(repeating: 0, count: 32)
    let a = SavedHost(id: "a", name: "duplicate label", endpoint: nil, publicKey: key, credential: .token("a"), relay: nil)
    let b = SavedHost(id: "b", name: "duplicate label", endpoint: nil, publicKey: Data(repeating: 7, count: 32), credential: .token("b"), relay: nil)
    let alias = SavedHost(id: "alias", name: "alias", endpoint: nil, publicKey: key, credential: .token("c"), relay: nil)
    let fingerprint = "Zmh6rfhivXdsj8GL"
    #expect(NotificationRoute.fingerprint(key) == fingerprint)
    let payload: JSON = .object(["orca": .object([
        "kind": .string("alert"), "hostFingerprint": .string(fingerprint), "paneKey": .string("bot-item:uid_17")
    ])])
    let parsed = try #require(NotificationRoute(notification: payload))
    #expect(parsed.destination == .item("uid_17", bot: nil))
    #expect(parsed.candidates([b, a]).map(\.id) == ["a"])
    #expect(parsed.candidates([b, a, alias]).isEmpty)
    #expect(NotificationRoute(notification: .object(["kind": .string("dismiss"), "hostFingerprint": .string(fingerprint)])) == nil)
}

@Test func recoveryTransitionsIgnoreStaleNetworkSignalsWhileBackgrounded() {
    var state = HostRecoveryState()
    #expect(state.network(signature: "wifi", reachable: true) == .unchanged)
    #expect(state.scene(active: true) == .reconnect)
    #expect(state.network(signature: "wifi", reachable: true) == .unchanged)
    #expect(state.network(signature: "none", reachable: false) == .pause)
    #expect(state.scene(active: false) == .pause)
    #expect(state.network(signature: "cell", reachable: true) == .unchanged)
    #expect(state.scene(active: true) == .reconnect)
    #expect(state.network(signature: "wifi-even-when-both-online", reachable: true) == .reconnect)
}

@Test func pushRegistrationUsesHostOwnedDeviceIdentityAndUnregistersWithNull() async throws {
    let peer = PushFixture()
    let rpc = LogicalRPC { DialedHost(channel: peer, path: .direct, relayEndpoint: nil, transcriptHash: Data()) }
    let state = HostPushRegistration()
    let payload = try #require(PushRegistration(token: Data([0, 0xA7, 0xFF]), environment: .sandbox))
    #expect(await state.reconcile(payload, on: rpc) == .ready)
    #expect(await state.reconcile(payload, on: rpc) == .ready)
    let rotated = try #require(PushRegistration(token: Data([2, 9, 0]), environment: .production))
    #expect(await state.reconcile(rotated, on: rpc) == .ready)
    #expect(await state.reconcile(nil, on: rpc) == .removed)
    let messages = await peer.writes
    #expect(messages == [
        .object(["platform": .string("ios"), "token": .string("00a7ff"), "apnsEnvironment": .string("sandbox"),
                 "filter": .object(["onlyWhenDesktopAway": .bool(true), "onlyWhenAgentNeedsInput": .bool(false), "sound": .bool(true)])]),
        .object(["platform": .string("ios"), "token": .string("020900"), "apnsEnvironment": .string("production"),
                 "filter": .object(["onlyWhenDesktopAway": .bool(true), "onlyWhenAgentNeedsInput": .bool(false), "sound": .bool(true)])]),
        .null
    ])
    await rpc.disconnect()
}

private actor PushFixture: RPCChannel {
    private(set) var writes: [JSON] = []

    func call(_ method: String, _ params: JSON) throws -> JSON {
        switch method {
        case "status.get":
            return .object(["runtimeId": .string("fixture-host"), "capabilities": .array([.string("notifications.remote-push.v1")])])
        case "notifications.registerPush":
            writes.append(params)
            return .object(["registered": .bool(true), "registrationId": .string("receipt")])
        case "notifications.unregisterPush":
            writes.append(params)
            return .object(["unregistered": .bool(true)])
        default: throw OrcaError.malformed("Unknown test request.")
        }
    }
    func subscribe(_ method: String, _ params: JSON) throws -> AsyncThrowingStream<JSON, Error> { throw OrcaError.disconnected }
    func disconnect() {}
}

@Test func restartedRuntimeKeepsThePinnedPairingButRequiresTheEnrolledDevice() throws {
    let credential = DeviceCredential.key(deviceId: "enrolled", secret: Data(repeating: 1, count: 32))
    let current = try HostStatus(.object(["runtimeId": .string("new-runtime"), "pairedDeviceId": .string("enrolled")]))
    let other = try HostStatus(.object(["runtimeId": .string("new-runtime"), "pairedDeviceId": .string("other")]))
    #expect(current.acceptsPairedIdentity(savedRuntime: "old-runtime", credential: credential))
    #expect(!other.acceptsPairedIdentity(savedRuntime: "old-runtime", credential: credential))
}

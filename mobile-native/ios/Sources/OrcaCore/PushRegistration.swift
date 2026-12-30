import Foundation
import OrcaProtocol
import OrcaTransport

public enum APNSEnvironment: String, Codable, Sendable { case sandbox, production }

public struct PushFilter: Equatable, Sendable {
    public var onlyWhenDesktopAway: Bool
    public var onlyWhenAgentNeedsInput: Bool
    public var sound: Bool

    public init(onlyWhenDesktopAway: Bool = true, onlyWhenAgentNeedsInput: Bool = false, sound: Bool = true) {
        self.onlyWhenDesktopAway = onlyWhenDesktopAway
        self.onlyWhenAgentNeedsInput = onlyWhenAgentNeedsInput
        self.sound = sound
    }
}

public struct PushRegistration: Equatable, Sendable {
    public static let capability = "notifications.remote-push.v1"
    public let token: Data
    public let environment: APNSEnvironment
    public let filter: PushFilter

    public init?(token: Data, environment: APNSEnvironment, filter: PushFilter = PushFilter()) {
        guard !token.isEmpty, token.count <= 2048 else { return nil }
        self.token = token
        self.environment = environment
        self.filter = filter
    }

    public var parameters: JSON {
        .object([
            "platform": .string("ios"),
            "token": .string(token.map { String(format: "%02x", $0) }.joined()),
            "apnsEnvironment": .string(environment.rawValue),
            "filter": .object([
                "onlyWhenDesktopAway": .bool(filter.onlyWhenDesktopAway),
                "onlyWhenAgentNeedsInput": .bool(filter.onlyWhenAgentNeedsInput),
                "sound": .bool(filter.sound)
            ])
        ])
    }
}

public enum PushSyncState: Equatable, Sendable {
    case ready, removed, unsupported, failure(String), superseded
}

public actor HostPushRegistration {
    private enum Desired: Equatable, Sendable { case registered(PushRegistration), removed }
    private var completed: (Desired, Date)?
    private var pending: Task<PushSyncState, Never>?
    private var revision: UInt64 = 0
    private var pendingDesired: Desired?

    public init() {}

    public func reconcile(_ registration: PushRegistration?, on rpc: LogicalRPC, now: Date = Date()) async -> PushSyncState {
        let desired = registration.map(Desired.registered) ?? .removed
        if let pending, pendingDesired == desired { return await pending.value }
        if pending == nil, let completed, completed.0 == desired, now.timeIntervalSince(completed.1) < 12 * 3600 {
            return desired == .removed ? .removed : .ready
        }
        revision &+= 1
        let stamp = revision
        let previous = pending
        let operation = Task {
            _ = await previous?.value
            guard stamp == revision else { return PushSyncState.superseded }
            do {
                let status = try await OrcaService(rpc: rpc).status()
                guard status.capabilities.contains(PushRegistration.capability) else { return .unsupported }
                switch desired {
                case let .registered(value):
                    let result = try await rpc.call("notifications.registerPush", value.parameters, mutating: true)
                    guard result["registered"].bool == true, result["registrationId"].string?.isEmpty == false else {
                        return .failure(result["reason"].string ?? "invalid_registration_receipt")
                    }
                    return .ready
                case .removed:
                    let result = try await rpc.call("notifications.unregisterPush", .null, mutating: true)
                    // A successful false receipt also proves the device has no route.
                    return result["unregistered"].bool == nil ? .failure("invalid_unregistration_receipt") : .removed
                }
            } catch {
                return .failure(error.localizedDescription)
            }
        }
        pending = operation
        pendingDesired = desired
        let value = await operation.value
        guard stamp == revision else { return .superseded }
        pending = nil
        pendingDesired = nil
        if value == .ready || value == .removed { completed = (desired, now) }
        return value
    }
}

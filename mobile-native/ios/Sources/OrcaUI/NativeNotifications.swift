import Foundation
import Observation
import OrcaProtocol
import OrcaCore

@MainActor @Observable
public final class NativeNotifications {
    public static let shared = NativeNotifications()
    public private(set) var token: Data?
    public private(set) var permission: String = "尚未请求"
    public private(set) var problem: String?
    public private(set) var tap: Tap?
    public private(set) var revision = 0
    private var recentTapIDs: [String] = []

    public struct Tap: Equatable, Sendable {
        public let id: String
        public let route: NotificationRoute
    }

    public var environment: APNSEnvironment? {
        APNSEnvironment(rawValue: Bundle.main.object(forInfoDictionaryKey: "OrcaAPNSEnvironment") as? String ?? "")
    }
    public var topic: String { Bundle.main.object(forInfoDictionaryKey: "OrcaAPNSTopic") as? String ?? "" }
    public var expectedGateway: String { Bundle.main.object(forInfoDictionaryKey: "OrcaPushGateway") as? String ?? "" }

    private init() {}

    public func open(_ payload: JSON, id: String) {
        guard !recentTapIDs.contains(id), let route = NotificationRoute(notification: payload) else { return }
        recentTapIDs.append(id)
        if recentTapIDs.count > 32 { recentTapIDs.removeFirst() }
        tap = Tap(id: id, route: route)
        revision &+= 1
    }

    func consumeTap(_ id: String) { if tap?.id == id { tap = nil } }

    func receiveSignal() { revision &+= 1 }

    #if os(iOS)
    func updatePermission(register: Bool) async {
        let state = await UNUserNotificationCenter.current().notificationSettings()
        switch state.authorizationStatus {
        case .notDetermined: permission = "尚未请求"
        case .denied: permission = "系统通知权限已关闭"
        case .authorized, .provisional, .ephemeral: permission = "系统已授权"
        @unknown default: permission = "权限状态未知"
        }
        if [.authorized, .provisional, .ephemeral].contains(state.authorizationStatus) {
            if register {
                guard environment != nil, topic == Bundle.main.bundleIdentifier else {
                    problem = "请核对 APNs 环境和应用标识。"
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
            }
        } else {
            token = nil
        }
    }

    func enable() async {
        problem = nil
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            await updatePermission(register: true)
        } catch {
            problem = "系统无法请求通知权限。"
        }
    }

    func disable() {
        UIApplication.shared.unregisterForRemoteNotifications()
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(0) }
        token = nil
        problem = nil
    }

    func setToken(_ value: Data) { token = value; problem = nil }
    func failed() { problem = "APNs 注册失败，请检查网络、签名与推送权限。"; token = nil }
    #else
    func updatePermission(register: Bool) async {}
    func enable() async {}
    func disable() {}
    #endif
}

#if os(iOS)
import UIKit
import UserNotifications

public final class OrcaNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    public func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        NativeNotifications.shared.setToken(token)
    }

    public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        NativeNotifications.shared.failed()
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let payload = Self.decode(response.notification.request.content.userInfo) else { return }
        let id = response.notification.request.identifier
        await NativeNotifications.shared.open(payload, id: id)
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        guard let payload = Self.decode(notification.request.content.userInfo) else { return [] }
        if (payload["orca"].object == nil ? payload : payload["orca"])["kind"].string == "dismiss" {
            await Self.dismiss(payload, in: center)
            return []
        }
        guard NotificationRoute(notification: payload) != nil else { return [] }
        await NativeNotifications.shared.receiveSignal()
        return [.banner, .list, .badge, .sound]
    }

    public func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let payload = Self.decode(userInfo) else { return .noData }
        if await Self.dismiss(payload, in: .current()) { return .newData }
        NativeNotifications.shared.receiveSignal()
        return .noData
    }

    private nonisolated static func decode(_ userInfo: [AnyHashable: Any]) -> JSON? {
        guard JSONSerialization.isValidJSONObject(userInfo), let bytes = try? JSONSerialization.data(withJSONObject: userInfo),
              bytes.count <= 8192 else { return nil }
        return try? JSON.parse(bytes)
    }

    @discardableResult
    private nonisolated static func dismiss(_ payload: JSON, in center: UNUserNotificationCenter) async -> Bool {
        let signal = payload["orca"].object == nil ? payload : payload["orca"]
        guard signal["kind"].string == "dismiss", let id = signal["notificationId"].string,
              let fingerprint = signal["hostFingerprint"].string else { return false }
        let targets = await center.deliveredNotifications().compactMap { item -> String? in
            guard let content = decode(item.request.content.userInfo) else { return nil }
            let value = content["orca"].object == nil ? content : content["orca"]
            guard value["hostFingerprint"].string == fingerprint, value["notificationId"].string == id,
                  value["notificationEpoch"] == signal["notificationEpoch"],
                  value["notificationSeq"] == signal["notificationSeq"] else { return nil }
            return item.request.identifier
        }
        if !targets.isEmpty { center.removeDeliveredNotifications(withIdentifiers: targets) }
        return !targets.isEmpty
    }
}
#endif

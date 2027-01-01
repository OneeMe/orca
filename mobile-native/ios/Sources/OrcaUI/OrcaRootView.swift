import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport
import OrcaTerminal
import Network

#if os(iOS)
import UIKit
import UserNotifications
#endif

public struct OrcaRootView: View {
    @State private var hosts: [SavedHost] = []
    @State private var pairingRequest: PairingRequest?
    @State private var error: String?
    @State private var preferences = SidebarPreferences()
    @State private var pool: HostConnectionPool
    @State private var recovery = UIConnectionRecovery(active: false)
    @State private var lifecycle = HostRecoveryState()
    @State private var transition: Task<Void, Never>?
    @State private var transitionID = 0
    @State private var settings = false
    @State private var loaded = false
    @State private var requested: RouteRequest?
    @State private var failedRoute: NotificationRoute?
    @State private var displayed: Displayed?
    @State private var retry = 0
    @State private var hostPaths: [String: HostPath] = [:]
    @State private var pendingCounts: [String: Int] = [:]
    @State private var pushStates: [String: PushSyncState] = [:]
    @Environment(\.scenePhase) private var scene
    @AppStorage("orca.push.preference") private var pushPreference = ""
    @AppStorage("orca.shell.preferences.v1") private var persisted = Data()
    private let store: any CredentialStore

    private var notifications: NativeNotifications { .shared }

    public init(store: any CredentialStore = KeychainCredentialStore()) {
        self.store = store
        _pool = State(initialValue: HostConnectionPool(store: store))
    }

    public var body: some View {
        Group {
            if let host = hosts.first(where: { $0.id == preferences.host }) ?? hosts.first {
                HostWorkspace(host: host, hosts: hosts, preferences: $preferences, rpc: pool.link(host),
                              pair: { pairingRequest = PairingRequest() }, settings: { settings = true })
                    .id(host.id)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.system(size: 40, weight: .light))
                        .frame(width: 84, height: 84)
                        .orcaGlass(RoundedRectangle(cornerRadius: 27))
                    Text("Orca Native").font(.largeTitle.weight(.semibold))
                    Text("配对 Orca Desktop 或 Orca Server，打开你的 Bot 对话。")
                        .foregroundStyle(OrcaTheme.muted)
                        .multilineTextAlignment(.center)
                    Button("配对宿主", systemImage: "plus") { pairingRequest = PairingRequest() }
                        .buttonStyle(.borderedProminent)
                    Button("设置", systemImage: "gearshape") { settings = true }
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(OrcaTheme.ink)
        .background(OrcaTheme.canvas.ignoresSafeArea())
        .tint(OrcaTheme.blue)
        .preferredColorScheme(.dark)
        .environment(\.orcaRecovery, recovery)
        .onOpenURL { url in
            if url.scheme == "orca", url.host == "pair", (try? PairingOffer.parse(url.absoluteString)) != nil {
                pairingRequest = PairingRequest(code: url.absoluteString)
            } else if let route = NotificationRoute(url: url) {
                failedRoute = nil
                requested = RouteRequest(route: route)
            } else if url.scheme == "orca" {
                error = "这个 Orca 链接无法打开。"
            }
        }
        .onChange(of: notifications.tap, initial: true) { _, tap in
            if let tap {
                failedRoute = nil
                requested = RouteRequest(route: tap.route)
                notifications.consumeTap(tap.id)
            }
        }
        .onChange(of: scene, initial: true) { _, phase in
            if phase != .inactive { apply(lifecycle.scene(active: phase == .active)) }
        }
        .task { await monitorNetwork() }
        .task(id: RouteKey(id: requested?.id, ready: loaded && recovery.active, revision: recovery.revision)) {
            if loaded && recovery.active, let requested { await open(requested) }
        }
        .task(id: PushKey(revision: retry + notifications.revision, recovery: recovery, hosts: hosts.map(\.id),
                          preference: pushPreference, token: notifications.token)) {
            guard recovery.active else { return }
            await notifications.updatePermission(register: pushPreference == "enabled" && notifications.token == nil)
            while !Task.isCancelled {
                await synchronize()
                do { try await Task.sleep(for: .seconds(40)) } catch { break }
            }
        }
        .task {
            if let saved = try? JSONDecoder().decode(SidebarPreferences.self, from: persisted) {
                preferences = saved
            }
            await reload()
        }
        .onChange(of: preferences) { _, value in
            if let encoded = try? JSONEncoder().encode(value) { persisted = encoded }
        }
        .sheet(item: $pairingRequest, onDismiss: { Task { await reload() } }) { request in
            PairingView(pairing: Pairing(store: store), initialCode: request.code) { host in
                hosts = hosts.filter { $0.id != host.id } + [host]
                preferences.host = host.id
            }
            .orcaSheet()
        }
        .sheet(isPresented: $settings) {
            NativeSettings(hosts: hosts, selected: preferences.host ?? hosts.first?.id, pending: pendingCounts,
                           pushStates: pushStates, paths: hostPaths, notifications: notifications, pushPreference: $pushPreference,
                           choose: { preferences.host = $0 }, retry: { retry += 1 }, pair: { pairingRequest = PairingRequest() })
                .orcaSheet()
        }
        .sheet(item: $displayed) { value in
            OpenNotificationView(target: value.target, host: value.host).orcaSheet()
        }
        .alert("Orca", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            if let failedRoute {
                Button("重试打开") { requested = RouteRequest(route: failedRoute) }
            }
            Button("关闭", role: .cancel) { failedRoute = nil }
        } message: { Text(error ?? "") }
    }

    private func reload() async {
        do { hosts = try await store.hosts() }
        catch { self.error = error.localizedDescription }
        loaded = true
    }

    private func apply(_ decision: HostRecoveryState.Decision) {
        guard decision != .unchanged else { return }
        transitionID += 1
        let stamp = transitionID
        recovery = UIConnectionRecovery(active: false, revision: stamp)
        hostPaths = [:]
        let previous = transition
        transition = Task {
            await previous?.value
            await pool.disconnect()
            guard stamp == transitionID else { return }
            if decision == .reconnect { recovery = UIConnectionRecovery(active: true, revision: stamp) }
        }
    }

    private func monitorNetwork() async {
        let monitor = NWPathMonitor()
        let (stream, continuation) = AsyncStream<(String, Bool)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            let signature = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted()
            continuation.yield(("\(path.status)-\(path.isExpensive)-\(path.isConstrained)-\(signature)", path.status == .satisfied))
        }
        monitor.start(queue: DispatchQueue(label: "orca.native.network"))
        defer { monitor.cancel() }
        for await update in stream { apply(lifecycle.network(signature: update.0, reachable: update.1)) }
    }

    private func synchronize() async {
        let inputs = hosts.map { ($0.id, pool.link($0), pool.push($0)) }
        let preference = pushPreference
        let registration = if let data = notifications.token, let environment = notifications.environment {
            PushRegistration(token: data, environment: environment)
        } else { nil as PushRegistration? }
        let shouldRemove = preference == "disabled" || (preference == "enabled" && notifications.permission == "系统通知权限已关闭")
        let revision = recovery.revision
        let expectedToken = notifications.token
        for offset in stride(from: 0, to: inputs.count, by: 2) {
            let results = await withTaskGroup(of: (String, Int?, HostPath?, PushSyncState?).self) { group in
                for (id, link, push) in inputs.dropFirst(offset).prefix(2) {
                    group.addTask {
                        let service = OrcaService(rpc: link)
                        let counts = try? await service.sidebarActivityChecked().decisions.values.reduce(0, +)
                        let path = counts == nil ? nil : try? await link.connect().path
                        let state: PushSyncState?
                        if shouldRemove { state = await push.reconcile(nil, on: link) }
                        else if preference == "enabled", let registration { state = await push.reconcile(registration, on: link) }
                        else { state = nil }
                        return (id, counts, path, state)
                    }
                }
                var results: [(String, Int?, HostPath?, PushSyncState?)] = []
                for await result in group { results.append(result) }
                return results
            }
            guard !Task.isCancelled, revision == recovery.revision, preference == pushPreference,
                  expectedToken == notifications.token else { return }
            for (id, count, path, state) in results {
                hostPaths[id] = path
                if let count { pendingCounts[id] = count }
                if let state, state != .superseded { pushStates[id] = state }
            }
        }
        #if os(iOS)
        if preference == "enabled", notifications.token != nil {
            try? await UNUserNotificationCenter.current().setBadgeCount(min(999, hosts.reduce(0) { $0 + pendingCounts[$1.id, default: 0] }))
        }
        #endif
    }

    private func open(_ request: RouteRequest) async {
        let candidates = request.route.candidates(hosts)
        guard !candidates.isEmpty else {
            failedRoute = request.route
            error = "找不到此链接对应的已配对宿主。"
            requested = nil
            return
        }
        if candidates.count == 1 { preferences.host = candidates[0].id }
        let inputs = candidates.map { ($0, pool.link($0)) }
        var matches: [(SavedHost, OpenedDestination)] = []
        var failure: String?
        for offset in stride(from: 0, to: inputs.count, by: 2) {
            let found = await withTaskGroup(of: (SavedHost, OpenedDestination?, String?).self) { group in
                for (host, link) in inputs.dropFirst(offset).prefix(2) {
                    group.addTask {
                        do { return (host, try await DestinationReader.open(request.route, host: host, link: link), nil) }
                        catch { return (host, nil, error.localizedDescription) }
                    }
                }
                var matches: [(SavedHost, OpenedDestination?, String?)] = []
                for await match in group { matches.append(match) }
                return matches
            }
            guard !Task.isCancelled, requested?.id == request.id else { return }
            for (host, target, reason) in found {
                if let target { matches.append((host, target)) }
                else { failure = reason }
            }
            if matches.count > 1 { break }
        }
        guard !Task.isCancelled, requested?.id == request.id else { return }
        if matches.count == 1, let (host, target) = matches.first {
            failedRoute = nil
            preferences.host = host.id
            if case .host = target { displayed = nil }
            else { displayed = Displayed(host: host, target: target) }
        } else {
            failedRoute = request.route
            error = matches.count > 1 ? "多台宿主均有此目标，请使用带宿主标识的链接。" : (failure ?? "这个链接的目标已不可用。")
        }
        requested = nil
    }

    private struct RouteRequest {
        let id = UUID()
        let route: NotificationRoute
    }
    private struct PairingRequest: Identifiable {
        let id = UUID()
        var code = ""
    }
    private struct Displayed: Identifiable {
        let id = UUID()
        let host: SavedHost
        let target: OpenedDestination
    }
    private struct RouteKey: Equatable {
        let id: UUID?
        let ready: Bool
        let revision: Int
    }
    private struct PushKey: Equatable {
        let revision: Int
        let recovery: UIConnectionRecovery
        let hosts: [String]
        let preference: String
        let token: Data?
    }
}

private struct PairingView: View {
    let pairing: Pairing
    let didPair: (SavedHost) -> Void

    init(pairing: Pairing, initialCode: String, didPair: @escaping (SavedHost) -> Void) {
        self.pairing = pairing
        self.didPair = didPair
        _code = State(initialValue: initialCode)
    }
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @FocusState private var codeFocused: Bool
    @State private var offer: PairingOffer?
    @State private var error: String?
    @State private var pairingInProgress = false
    #if os(iOS)
    @State private var scanning = false
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("Mobile pairing code", systemImage: "link")
                        .font(.headline)
                    SecureField("Paste a pairing code", text: $code)
                        .focused($codeFocused)
                        .padding(14)
                        .orcaGlass(RoundedRectangle(cornerRadius: 14))
                        .disabled(pairingInProgress)
                    #if os(iOS)
                    Button("Scan QR code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .disabled(pairingInProgress)
                    #endif

                    if let offer {
                        VStack(alignment: .leading, spacing: 12) {
                            Label(offer.directURL?.host ?? "Orca Relay", systemImage: "desktopcomputer")
                                .font(.headline)
                            if let fingerprint = offer.fingerprint {
                                Text(fingerprint).font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(OrcaTheme.muted)
                                    .accessibilityLabel("Host fingerprint \(fingerprint)")
                            }
                            Button("Pair this host") { Task { await connect(offer) } }
                                .buttonStyle(.borderedProminent)
                                .disabled(pairingInProgress)
                        }
                        .orcaCard()
                    } else {
                        Button("Review pairing code") { review(code) }
                            .buttonStyle(.borderedProminent)
                            .disabled(code.isEmpty || pairingInProgress)
                    }
                    if pairingInProgress { ProgressView("Connecting…") }
                    if let error { Text(error).foregroundStyle(.red) }
                }
                .padding(24)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(.clear)
            .navigationTitle("Pair host")
            .toolbar { OrcaCloseItem(title: "Cancel", disabled: pairingInProgress) { dismiss() } }
            .onChange(of: code) { _, _ in offer = nil }
            .interactiveDismissDisabled(pairingInProgress)
            #if os(iOS)
            .sheet(isPresented: $scanning) {
                ScannerView { value in
                    scanning = false
                    review(value)
                }
            }
            #endif
        }
    }

    private func review(_ value: String) {
        do {
            offer = try PairingOffer.parse(value)
            error = nil
            codeFocused = false
        }
        catch { offer = nil; self.error = error.localizedDescription }
    }

    private func connect(_ offer: PairingOffer) async {
        pairingInProgress = true
        defer { pairingInProgress = false }
        do {
            #if os(iOS)
            let label = UIDevice.current.name
            #else
            let label = "Orca Native"
            #endif
            let host = try await pairing.pair(offer, deviceLabel: label)
            didPair(host)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

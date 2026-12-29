import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport

#if os(iOS)
import UIKit
#endif

public struct OrcaRootView: View {
    @State private var hosts: [SavedHost] = []
    @State private var showPairing = false
    @State private var error: String?
    private let store: any CredentialStore

    public init(store: any CredentialStore = KeychainCredentialStore()) { self.store = store }

    public var body: some View {
        NavigationStack {
            List(hosts) { host in
                NavigationLink {
                    HostView(host: host)
                } label: {
                    Label(host.name, systemImage: "desktopcomputer")
                }
            }
            .overlay {
                if hosts.isEmpty {
                    ContentUnavailableView("No paired hosts", systemImage: "desktopcomputer",
                                           description: Text("Pair with Orca Desktop or an Orca Server."))
                }
            }
            .navigationTitle("Hosts")
            .toolbar {
                Button("Pair host", systemImage: "plus") { showPairing = true }
            }
            .task { await reload() }
            .sheet(isPresented: $showPairing, onDismiss: { Task { await reload() } }) {
                PairingView(pairing: Pairing(store: store))
            }
            .alert("Could not load hosts", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    private func reload() async {
        do { hosts = try await store.hosts() }
        catch { self.error = error.localizedDescription }
    }
}

private struct PairingView: View {
    let pairing: Pairing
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
            Form {
                Section("Mobile pairing code") {
                    SecureField("Paste a pairing code", text: $code)
                        .focused($codeFocused)
                        .disabled(pairingInProgress)
                    #if os(iOS)
                    Button("Scan QR code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .disabled(pairingInProgress)
                    #endif
                }
                if let offer {
                    Section("Confirm host") {
                        Text(offer.directURL?.host ?? "Orca Relay")
                        if let fingerprint = offer.fingerprint {
                            Text(fingerprint).font(.system(.footnote, design: .monospaced))
                                .accessibilityLabel("Host fingerprint \(fingerprint)")
                        }
                        Button("Pair this host") { Task { await connect(offer) } }
                            .disabled(pairingInProgress)
                    }
                } else {
                    Button("Review pairing code") { review(code) }.disabled(code.isEmpty || pairingInProgress)
                }
                if pairingInProgress { ProgressView("Connecting…") }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Pair host")
            .toolbar { Button("Cancel", role: .cancel) { dismiss() }.disabled(pairingInProgress) }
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
            _ = try await pairing.pair(offer, deviceLabel: label)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private struct HostView: View {
    let host: SavedHost
    @State private var connection: LogicalRPC
    @State private var status: HostStatus?
    @State private var bots: [Bot] = []
    @State private var path: HostPath?
    @State private var error: String?
    @Environment(\.scenePhase) private var phase

    init(host: SavedHost) {
        self.host = host
        _connection = State(initialValue: LogicalRPC { try await Pairing.dial(host) })
    }

    private var service: OrcaService { OrcaService(rpc: connection) }

    var body: some View {
        List {
            Section {
                if let path {
                    Label(path == .relay ? "Connected via Relay" : "Connected directly", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else if let error {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") { Task { await load() } }
                } else {
                    ProgressView("Connecting…")
                }
            }
            Section {
                NavigationLink("Terminal transcript") { TerminalTranscriptScreen(service: service) }
                    .disabled(path == nil)
            }
            Section("Bots") {
                ForEach(bots) { bot in
                    NavigationLink {
                        BotChatView(service: service, host: host, bot: bot, capabilities: status?.capabilities ?? [])
                    } label: {
                        VStack(alignment: .leading) {
                            Text(bot.name)
                            if let provider = bot.provider {
                                Text(provider).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(path == nil)
                }
                if path != nil, bots.isEmpty { Text("No Bots on this host.").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(host.name)
        .task { await load() }
        .refreshable { await load() }
        .onChange(of: phase) { _, next in
            if next == .active { Task { await load() } }
        }
    }

    private func load() async {
        error = nil
        do {
            let ready = try await connection.connect()
            status = try await service.status()
            bots = try await service.bots()
            path = ready.path
        } catch {
            path = nil
            self.error = error.localizedDescription
        }
    }
}

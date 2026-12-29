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
    @State private var preferences = SidebarPreferences()
    @AppStorage("orca.shell.preferences.v1") private var persisted = Data()
    private let store: any CredentialStore

    public init(store: any CredentialStore = KeychainCredentialStore()) { self.store = store }

    public var body: some View {
        Group {
            if let host = hosts.first(where: { $0.id == preferences.host }) ?? hosts.first {
                HostWorkspace(host: host, hosts: hosts, preferences: $preferences,
                              pair: { showPairing = true })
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
                    Button("配对宿主", systemImage: "plus") { showPairing = true }
                        .buttonStyle(.borderedProminent)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(OrcaTheme.ink)
        .background(OrcaTheme.canvas.ignoresSafeArea())
        .tint(OrcaTheme.blue)
        .preferredColorScheme(.dark)
        .task {
            if let saved = try? JSONDecoder().decode(SidebarPreferences.self, from: persisted) {
                preferences = saved
            }
            await reload()
        }
        .onChange(of: preferences) { _, value in
            if let encoded = try? JSONEncoder().encode(value) { persisted = encoded }
        }
        .sheet(isPresented: $showPairing, onDismiss: { Task { await reload() } }) {
            PairingView(pairing: Pairing(store: store)) { host in
                hosts = hosts.filter { $0.id != host.id } + [host]
                preferences.host = host.id
            }
            .orcaSheet()
        }
        .alert("Could not load hosts", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func reload() async {
        do { hosts = try await store.hosts() }
        catch { self.error = error.localizedDescription }
    }
}

private struct PairingView: View {
    let pairing: Pairing
    let didPair: (SavedHost) -> Void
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
            let host = try await pairing.pair(offer, deviceLabel: label)
            didPair(host)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

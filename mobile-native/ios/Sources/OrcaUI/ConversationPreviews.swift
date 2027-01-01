import Foundation
import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport
import OrcaVisuals

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct AttachmentPreview: View {
    let file: ChatAttachment
    let client: AttachmentClient
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var bytes: Data?
    @State private var notice: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                if let notice { Text(notice).foregroundStyle(.secondary) }
                else if let text { Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                else if let bytes { picture(bytes) }
                else { ProgressView() }
            }
            .padding()
            .navigationTitle(file.name)
            .toolbar { OrcaCloseItem(title: "Close") { dismiss() } }
            .task {
                do {
                    if file.image { bytes = try await client.image(file.path) }
                    else { text = try await client.text(file.path) }
                } catch { if !Task.isCancelled { notice = error.localizedDescription } }
            }
        }
    }

    @ViewBuilder private func picture(_ bytes: Data) -> some View {
        #if os(iOS)
        if let image = UIImage(data: bytes) { Image(uiImage: image).resizable().scaledToFit() }
        else { Text("This image could not be displayed.") }
        #elseif os(macOS)
        if let image = NSImage(data: bytes) { Image(nsImage: image).resizable().scaledToFit() }
        else { Text("This image could not be displayed.") }
        #endif
    }
}

struct VisualPreview: View {
    let reference: VisualReference
    let scope: VisualScope
    let rpc: LogicalRPC
    let allowedFiles: Set<String>
    @Environment(\.dismiss) private var dismiss
    @State private var current: VisualReference?
    @State private var document: VisualDocument?
    @State private var loadID = UUID()
    @State private var error: String?
    @State private var height = 440.0

    var body: some View {
        NavigationStack {
            Group {
                if let error { ContentUnavailableView(error, systemImage: "exclamationmark.triangle") }
                else if let document {
                    #if os(iOS)
                    GeometryReader { space in
                        SandboxWebView(document: document, allowedFiles: allowedFiles,
                                       onHeight: { height = $0 },
                                       onOpen: { current = $0; loadID = UUID() },
                                       onFailure: { error = $0 })
                            .frame(height: min(space.size.height, height))
                            .id(loadID)
                    }
                    #else
                    Text("Visual previews are available in the iOS app.")
                    #endif
                } else { ProgressView() }
            }
            .padding(12)
            .background(OrcaTheme.canvas.opacity(0.38))
            .navigationTitle((current ?? reference).title ?? (current ?? reference).file)
            .toolbar {
                OrcaCloseItem(title: "Close") { dismiss() }
                ToolbarItem(placement: .primaryAction) {
                    Button("Reload", systemImage: "arrow.clockwise") { loadID = UUID() }
                }
            }
            .task(id: loadID) {
                error = nil
                document = nil
                height = 440
                do {
                    let loaded = try await VisualReader.shared.read(current ?? reference, scope: scope, rpc: rpc)
                    if !Task.isCancelled { document = loaded }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
        .orcaSheet()
    }
}

struct DecisionEditor: View {
    let questions: [DecisionQuestion]
    let disabled: Bool
    let submit: ([String: DecisionAnswer]) -> Void
    @State private var draft: [String: DecisionAnswer] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 6) {
                    Text(question.title).font(.headline)
                    ForEach(question.choices) { choice in
                        let chosen = draft[question.id]?.options.contains(choice.id) == true
                        Button {
                            var answer = draft[question.id] ?? .init()
                            if chosen { answer.options.removeAll { $0 == choice.id } }
                            else if question.multi { answer.options.append(choice.id) }
                            else { answer.options = [choice.id]; answer.words = "" }
                            draft[question.id] = answer
                        } label: {
                            VStack(alignment: .leading) {
                                Label(choice.label, systemImage: chosen ? "checkmark.circle.fill" : "circle")
                                if let detail = choice.detail {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.borderless)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                    if question.allowsText {
                        TextField("Your answer", text: Binding(
                            get: { draft[question.id]?.words ?? "" },
                            set: { value in
                                var answer = draft[question.id] ?? .init()
                                answer.words = String(value.prefix(4096))
                                if !question.multi, !value.isEmpty { answer.options = [] }
                                draft[question.id] = answer
                            }
                        ), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                    }
                }
            }
            Button("Submit answer") { submit(draft) }.buttonStyle(.borderedProminent)
                .disabled(questions.isEmpty || !draft.values.contains { !$0.options.isEmpty || !$0.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }
        .disabled(disabled)
    }
}

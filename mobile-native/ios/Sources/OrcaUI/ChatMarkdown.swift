import Foundation
import SwiftUI
import OrcaMarkdown
import OrcaProtocol

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ChatMarkdown: View {
    let text: String
    let finished: Bool
    var openVisual: (VisualReference) -> Void = { _ in }
    @State private var layout = StreamingMarkdown()

    private struct Input: Equatable { let text: String; let finished: Bool }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(layout.stable) { block in
                MarkdownBlockView(block: block, openVisual: openVisual).equatable()
            }
            if let tail = layout.tail { MarkdownBlockView(block: tail, openVisual: openVisual) }
        }
        .onChange(of: Input(text: text, finished: finished), initial: true) { _, input in
            layout.update(input.text, finished: input.finished)
        }
        .environment(\.openURL, OpenURLAction { url in
            guard ["https", "http"].contains(url.scheme ?? ""), url.host != nil,
                  url.user == nil, url.password == nil else { return .discarded }
            return .systemAction
        })
    }
}

private struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let openVisual: (VisualReference) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block }

    var body: some View {
        switch block.content {
        case let .prose(text): inline(text)
        case let .heading(level, text):
            inline(text).font(level == 1 ? .title2.bold() : .headline)
        case let .list(lines):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        let marker = trimmed.prefix { !$0.isWhitespace }
                        Text(marker.count == 1 ? "•" : String(marker)).foregroundStyle(.secondary)
                        inline(trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces))
                    }
                }
            }
        case let .quote(text):
            HStack(alignment: .top) {
                Rectangle().fill(.secondary.opacity(0.3)).frame(width: 2)
                inline(text).foregroundStyle(.secondary)
            }
        case let .code(language, source, closed):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(language.isEmpty ? "Code" : language).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if closed {
                        Button("Copy code", systemImage: "document.on.document") { copy(source) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                ScrollView(.horizontal) { Text(source).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
            }
            .padding(10)
            .background(OrcaTheme.canvas, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(OrcaTheme.border) }
        case let .table(rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { row, cells in
                        GridRow {
                            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                                inline(cell).fontWeight(row == 0 ? .semibold : .regular)
                            }
                        }
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
        case let .visual(reference):
            Button { openVisual(reference) } label: {
                HStack(spacing: 10) {
                    Label(reference.title ?? reference.file, systemImage: "chart.bar.xaxis")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                }
                .padding(12)
                .orcaGlass(RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
        case let .truncated(text):
            Text(text).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func inline(_ text: String) -> some View {
        let formatted = try? AttributedString(markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))
        return Text(formatted ?? AttributedString(text))
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

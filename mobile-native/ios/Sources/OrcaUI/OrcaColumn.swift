import SwiftUI

struct OrcaColumn<Content: View, Controls: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        GeometryReader { proxy in
            ColumnLayout(proxy) {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                VStack(spacing: 0) { controls() }
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct ColumnLayout: Layout {
    private let size: CGSize
    private var page: CGRect
    private var secondPanel: CGRect?

    init(_ proxy: GeometryProxy) {
        size = proxy.size
        page = CGRect(origin: .zero, size: size)
        #if os(iOS)
        if #available(iOS 27.1, *) {
            for region in proxy.reservedRegions(kind: .occlusion) {
                exclude(region.frame)
            }
            for region in proxy.reservedRegions(kind: .division) {
                let fold = page.intersection(region.frame)
                guard !fold.isEmpty else { continue }
                if region.frame.width < region.frame.height, fold.minX > page.minX, fold.maxX < page.maxX {
                    secondPanel = page.divided(atDistance: fold.maxX - page.minX, from: .minXEdge).remainder
                    page = page.divided(atDistance: fold.minX - page.minX, from: .minXEdge).slice
                } else if region.frame.height <= region.frame.width, fold.minY > page.minY, fold.maxY < page.maxY {
                    secondPanel = page.divided(atDistance: fold.maxY - page.minY, from: .minYEdge).remainder
                    page = page.divided(atDistance: fold.minY - page.minY, from: .minYEdge).slice
                } else {
                    exclude(fold)
                }
            }
        }
        #endif
    }

    private mutating func exclude(_ frame: CGRect) {
        let overlap = page.intersection(frame)
        guard !overlap.isEmpty else { return }
        let choices = [
            page.divided(atDistance: overlap.minX - page.minX, from: .minXEdge).slice,
            page.divided(atDistance: page.maxX - overlap.maxX, from: .maxXEdge).slice,
            page.divided(atDistance: overlap.minY - page.minY, from: .minYEdge).slice,
            page.divided(atDistance: page.maxY - overlap.maxY, from: .maxYEdge).slice
        ]
        if let largest = choices.max(by: { $0.width * $0.height < $1.width * $1.height }) {
            page = largest
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var content = page
        let controls: CGRect
        let width = secondPanel?.width ?? page.width
        let height = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil)).height

        // A keyboard can leave too little space below the fold for the whole composer.
        if let secondPanel, height <= secondPanel.height {
            controls = secondPanel.divided(atDistance: height, from: .maxYEdge).slice
        } else {
            (controls, content) = page.divided(atDistance: height, from: .maxYEdge)
        }
        for (view, frame) in zip(subviews, [content, controls]) {
            let origin = CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY)
            view.place(at: origin, proposal: ProposedViewSize(frame.size))
        }
    }
}

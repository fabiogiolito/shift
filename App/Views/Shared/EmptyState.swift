import SwiftUI

/// `ContentUnavailableView` looking the same on the Mac and iOS, where its own colors and description size differ.
struct EmptyState<Actions: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    var description: Text?
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ContentUnavailableView {
            Label {
                // iOS ignores the `.secondary` style here, but not the color.
                BalancedText { Text(title).foregroundStyle(Color.secondary) }
            } icon: {
                Image(systemName: systemImage).foregroundStyle(.secondary)
            }
        } description: {
            BalancedText {
                #if os(macOS)
                description?.font(.callout).foregroundStyle(.secondary)
                #else
                description?.font(.subheadline).foregroundStyle(.secondary)
                #endif
            }
        } actions: {
            actions()
        }
    }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil) {
        self.init(title: title, systemImage: systemImage, description: description) { EmptyView() }
    }
}

/// Wraps its text at the narrowest width that keeps the same number of lines, so lines come out even
/// and no word hangs alone on the last one.
struct BalancedText: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        return text.sizeThatFits(ProposedViewSize(width: balancedWidth(text, proposal), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let width = balancedWidth(text, ProposedViewSize(width: bounds.width, height: nil))
        text.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: ProposedViewSize(width: width, height: nil))
    }

    private func balancedWidth(_ text: LayoutSubview, _ proposal: ProposedViewSize) -> CGFloat? {
        guard let width = proposal.width, width.isFinite else { return proposal.width }
        let height = text.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        // Binary search for the narrowest width that wraps to no more lines.
        var low: CGFloat = 0, high = width
        while high - low > 1 {
            let mid = (low + high) / 2
            if text.sizeThatFits(ProposedViewSize(width: mid, height: nil)).height > height { low = mid } else { high = mid }
        }
        return high
    }
}

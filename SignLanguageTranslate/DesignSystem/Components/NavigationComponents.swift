import SwiftUI

/// Quiet selection treatment shared by the app navigator and source browsers.
struct BrowserSelectionSurface: ViewModifier {
    var selected: Bool
    func body(content: Content) -> some View {
        content
            .padding(Spacing.md)
            .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget, alignment: .leading)
            .background(selected ? Palette.surfaceRaised : Palette.surface,
                        in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control)
                .strokeBorder(selected ? Palette.borderSelected : Palette.border, lineWidth: Metrics.borderWidth))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    func browserSelectionSurface(selected: Bool) -> some View {
        modifier(BrowserSelectionSurface(selected: selected))
    }
    func browserListChrome() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Palette.chrome)
            .font(Typo.body)
            .foregroundStyle(Palette.textSecondary)
    }
}

struct WorkspaceBrowseToolbar: ViewModifier {
    let action: () -> Void
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: action) {
                    SwiftUI.Label("Browse", systemImage: "rectangle.leadinghalf.inset.filled")
                        .font(Typo.control)
                        .frame(minHeight: Metrics.touchTarget)
                }
                .accessibilityHint("Show this section’s datasets, filters or settings")
            }
        }
    }
}

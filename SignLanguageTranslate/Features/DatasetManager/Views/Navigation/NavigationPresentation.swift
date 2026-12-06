import SwiftUI

/// Presentation only: section selections and service lifetimes belong elsewhere.
struct NavigationPresentation {
    enum Layout { case workspace, browser, expanded }
    private(set) var layout: Layout = .workspace
    var visibility: NavigationSplitViewVisibility = .detailOnly
    var compactColumn: NavigationSplitViewColumn = .detail

    mutating func resize(to width: CGFloat) {
        let next: Layout = width >= Metrics.threeColumnMinWidth ? .expanded
            : width >= Metrics.browserPairMinWidth ? .browser : .workspace
        guard next != layout else { return }
        layout = next
        visibility = next == .expanded ? .all : next == .browser ? .doubleColumn : .detailOnly
        compactColumn = .detail

    }

    /// The first render at a new width must already propose the new columns.
    func adapting(to width: CGFloat) -> Self {
        var copy = self
        copy.resize(to: width)
        return copy
    }

    mutating func browse() {
        visibility = layout == .expanded ? .all : .doubleColumn
        compactColumn = .content
    }

    mutating func showWorkspace() {
        compactColumn = .detail
        if layout == .workspace { visibility = .detailOnly }
    }

    mutating func selectSection() { browse() }
}

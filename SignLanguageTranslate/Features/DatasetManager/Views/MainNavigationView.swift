import SwiftUI
import SwiftData

/// Main navigation container using NavigationSplitView for iPad.
/// Provides a three-column layout: Sidebar, Content, and Detail.
struct MainNavigationView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(DownloadManager.self) private var downloadManager

    @State private var navigation: NavigationState
    @State private var showingDownloadsSheet = false

    @MainActor
    init(navigation: NavigationState? = nil) {
        _navigation = State(initialValue: navigation ?? NavigationState())
    }

    var body: some View {
        GeometryReader { geometry in
            NavigationColumns(navigation: navigation, width: geometry.size.width)
        }
        .overlay(alignment: .bottom) {
            DownloadNotificationBanner(isPresented: $showingDownloadsSheet)
                .animation(.easeInOut, value: downloadManager.isDownloading)
        }
        .sheet(isPresented: $showingDownloadsSheet) {
            NavigationStack {
                DownloadListView()
                    .navigationTitle("Downloads")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") {
                                showingDownloadsSheet = false
                            }
                        }
                    }
            }
        }
    }
}

/// Initialize column visibility from the parent's proposal before UIKit creates
/// the split controller. Updating it during the split's first layout can be
/// overwritten by UIKit's initial display-mode negotiation.
private struct NavigationColumns: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Bindable var navigation: NavigationState
    let width: CGFloat
    @State private var presentation: NavigationPresentation

    init(navigation: NavigationState, width: CGFloat) {
        self.navigation = navigation
        self.width = width
        var initial = NavigationPresentation()
        initial.resize(to: width)
        _presentation = State(initialValue: initial)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { presentation.adapting(to: width).visibility },
            set: { presentation.resize(to: width); presentation.visibility = $0 }
        ), preferredCompactColumn: Binding(
            get: { presentation.adapting(to: width).compactColumn },
            set: { presentation.resize(to: width); presentation.compactColumn = $0 }
        )) {
            SidebarView(
                selectedSection: Binding(
                    get: { navigation.selectedSection },
                    set: { navigation.selectSection($0); presentation.selectSection() }
                ),
                activeDownloadCount: downloadManager.activeCount
            )
            .navigationSplitViewColumnWidth(min: Metrics.sidebarMinWidth, ideal: Metrics.sidebarWidth, max: Metrics.sidebarMaxWidth)
        } content: {
            ContentColumnView(navigation: navigation, onShowWorkspace: { presentation.showWorkspace() })
                .navigationSplitViewColumnWidth(min: Metrics.browserMinWidth, ideal: Metrics.listColumnWidth, max: Metrics.browserMaxWidth)
        } detail: {
            DetailColumnView(navigation: navigation, onBrowse: { presentation.browse() })
                .navigationSplitViewColumnWidth(min: Metrics.workspaceMinWidth, ideal: Metrics.workspaceIdealWidth)
        }
        .id(navigation.stackGeneration)
        .navigationSplitViewStyle(.balanced)
        .tint(Palette.accent)
        .onChange(of: width) { _, width in presentation.resize(to: width) }
        .onChange(of: navigation.selectedSection) { _, _ in presentation.selectSection() }
    }
}

// MARK: - Navigation Section

/// Represents the main navigation sections in the sidebar.
enum NavigationSection: String, CaseIterable, Identifiable {
    case datasets = "Datasets"
    case downloads = "Downloads"
    case pipeline = "Pipeline"
    case training = "Training"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .datasets:
            return "folder.fill"
        case .downloads:
            return "arrow.down.circle.fill"
        case .pipeline:
            return "bolt.horizontal.fill"
        case .training:
            return "brain.head.profile"
        case .settings:
            return "gearshape.fill"
        }
    }

    var description: String {
        switch self {
        case .datasets:
            return "Manage downloaded datasets"
        case .downloads:
            return "View and manage downloads"
        case .pipeline:
            return "Extract features and sync to HuggingFace"
        case .training:
            return "Train sign language models"
        case .settings:
            return "App preferences and settings"
        }
    }
}

// MARK: - Previews

#Preview("Main Navigation") {
    MainNavigationView()
        .modelContainer(PersistenceController.preview.container)
        .environment(DownloadManager())
        .environment(ExtractionProgressTracker())
        .environmentObject(BatchExtractionService())
}

#Preview("Main Navigation - With Downloads") {
    let manager = DownloadManager()
    return MainNavigationView()
        .modelContainer(PersistenceController.preview.container)
        .environment(manager)
        .environment(ExtractionProgressTracker())
        .environmentObject(BatchExtractionService())
}

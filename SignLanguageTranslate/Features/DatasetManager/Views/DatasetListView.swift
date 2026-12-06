import SwiftUI
import SwiftData

/// Main list view showing all datasets organized by download status.
///
/// Features:
/// - Sections for Available, Downloading, Ready, and Failed datasets
/// - Pull to refresh
/// - Swipe actions (delete, pause)
/// - Search/filter capability
/// - Sort by name, size, status
/// - Context menu support
/// - Empty state handling
struct DatasetListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(DownloadManager.self) private var downloadManager

    @Query(sort: \Dataset.name) private var allDatasets: [Dataset]
    @Binding var selectedDataset: Dataset?
    var onShowWorkspace: () -> Void = {}
    @Query private var localVideos: [VideoSample]

    // MARK: - State

    @State private var searchText = ""
    @State private var sortOrder: SortOrder = .name
    @State private var showSortMenu = false
    @State private var expandedSections: Set<SectionType> = Set(SectionType.allCases)
    @State private var showDeleteConfirmation = false
    @State private var datasetToDelete: Dataset?
    @State private var isRefreshing = false

    // MARK: - Sort Order

    enum SortOrder: String, CaseIterable {
        case name = "Name"
        case size = "Size"
        case status = "Status"
        case dateAdded = "Date Added"

        var icon: String {
            switch self {
            case .name: return "textformat.abc"
            case .size: return "externaldrive.fill"
            case .status: return "circle.dashed"
            case .dateAdded: return "calendar"
            }
        }
    }

    // MARK: - Section Type

    enum SectionType: String, CaseIterable {
        case available = "Available to Download"
        case downloading = "Downloading"
        case ready = "Ready to Use"
        case failed = "Failed"
    }

    // MARK: - Body

    var body: some View {
        Group {
            if ModelQueries.isFirstRun(allDatasets) {
                DatasetListEmptyView()
            } else if filteredDatasets.isEmpty && !searchText.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                datasetList
            }
        }
        .navigationTitle("Datasets")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $searchText, prompt: "Search datasets")
        .toolbar { toolbarContent }
        .confirmationDialog(
            "Delete Dataset",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            deleteConfirmationButtons
        } message: {
            if let dataset = datasetToDelete {
                Text("Are you sure you want to delete \"\(dataset.name)\"? This will remove all downloaded files.")
            }
        }
        .animation(.easeInOut(duration: 0.3), value: allDatasets.count)
        .animation(.easeInOut(duration: 0.2), value: expandedSections)

        .task {
            // Initial sync
            if downloadManager.hasRecovered {
                syncAllDatasets()
            }
        }
        .onChange(of: downloadManager.hasRecovered) { _, recovered in
            if recovered {
                syncAllDatasets()
            }
        }
        .onChange(of: downloadManager.activeCount) { _, _ in
            syncAllDatasets()
        }
        .onChange(of: downloadManager.isPaused) { _, _ in
            syncAllDatasets()
        }
    }

    // MARK: - Dataset List

    private var datasetList: some View {
        List {
            // Downloading section (show first if active)
            if !downloadingDatasets.isEmpty {
                downloadingSection
            }

            // Available section
            if !availableDatasets.isEmpty {
                availableSection
            }

            // Ready section
            if !readyDatasets.isEmpty {
                readySection
            }

            // Failed section
            if !failedDatasets.isEmpty {
                failedSection
            }
        }
        .browserListChrome()
        .refreshable {
            await refreshDatasets()
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var downloadingSection: some View {
        Section {
            if expandedSections.contains(.downloading) {
                ForEach(downloadingDatasets) { dataset in
                    datasetRow(for: dataset)
                        .tag(dataset)
                        .swipeActions(edge: .leading) {
                            pauseSwipeAction(for: dataset)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            cancelSwipeAction(for: dataset)
                        }
                }

            }
        } header: {
            downloadingSectionHeader
        }
    }

    private var downloadingSectionHeader: some View {
        let pauseAction: (() -> Void)? = downloadManager.isDownloading ? { pauseAllDownloads() } : nil
        return sectionHeader(
            for: .downloading,
            count: downloadingDatasets.count,
            action: pauseAction,
            actionLabel: "Pause All",
            actionIcon: "pause.fill"
        )
    }

    @ViewBuilder
    private var availableSection: some View {
        Section {
            if expandedSections.contains(.available) {
                ForEach(availableDatasets) { dataset in
                    datasetRow(for: dataset)
                        .tag(dataset)
                        .swipeActions(edge: .trailing) {
                            downloadSwipeAction(for: dataset)
                        }
                }
            }
        } header: {
            sectionHeader(for: .available, count: availableDatasets.count)
        }
    }

    @ViewBuilder
    private var readySection: some View {
        Section {
            if expandedSections.contains(.ready) {
                ForEach(readyDatasets) { dataset in
                    datasetRow(for: dataset)
                        .tag(dataset)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            deleteSwipeAction(for: dataset)
                        }
                }
            }
        } header: {
            sectionHeader(for: .ready, count: readyDatasets.count)
        }
    }

    @ViewBuilder
    private var failedSection: some View {
        Section {
            if expandedSections.contains(.failed) {
                ForEach(failedDatasets) { dataset in
                    datasetRow(for: dataset)
                        .tag(dataset)
                        .swipeActions(edge: .trailing) {
                            retrySwipeAction(for: dataset)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            dismissErrorSwipeAction(for: dataset)
                        }
                }
            }
        } header: {
            sectionHeader(
                for: .failed,
                count: failedDatasets.count,
                action: retryAllFailed,
                actionLabel: "Retry All",
                actionIcon: "arrow.clockwise"
            )
        }
    }

    // MARK: - Section Header

    private func sectionHeader(
        for type: SectionType,
        count: Int,
        action: (() -> Void)? = nil,
        actionLabel: String? = nil,
        actionIcon: String? = nil
    ) -> some View {
        HStack(spacing: Spacing.xs) {
            Button { toggleSection(type) } label: {
                SectionHeader(eyebrow: type.rawValue, trailing: count.formatted())
                    .frame(minHeight: Metrics.touchTarget)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expandedSections.contains(type) ? "Expanded" : "Collapsed")
            if let action, let actionLabel, let actionIcon {
                Button(action: action) {
                    Image(systemName: actionIcon)
                        .frame(minWidth: Metrics.touchTarget, minHeight: Metrics.touchTarget)
                }
                .accessibilityLabel(actionLabel)
            }
        }
    }

    // MARK: - Dataset Row

    private func datasetRow(for dataset: Dataset) -> some View {
        Button { selectedDataset = dataset; onShowWorkspace() } label: {
            DatasetRowView(
                dataset: dataset,
                selected: selectedDataset?.id == dataset.id,
                localVideoCount: localVideos.lazy.filter { $0.datasetName == dataset.name }.count,
                onStartDownload: { startDownload(for: dataset) },
                onPauseDownload: { pauseDownload(for: dataset) },
                onCancelDownload: { cancelDownload(for: dataset) },
                onDeleteDataset: { confirmDelete(dataset) }
            )
        }
        .buttonStyle(.plain)
        .listRowBackground(Palette.chrome)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: Spacing.xs, leading: Spacing.md, bottom: Spacing.xs, trailing: Spacing.md))
    }

    // MARK: - Swipe Actions

    private func downloadSwipeAction(for dataset: Dataset) -> some View {
        Button {
            startDownload(for: dataset)
        } label: {
            SwiftUI.Label("Download", systemImage: "arrow.down.circle.fill")
        }
        .tint(.blue)
    }

    private func pauseSwipeAction(for dataset: Dataset) -> some View {
        Button {
            pauseDownload(for: dataset)
        } label: {
            SwiftUI.Label("Pause", systemImage: "pause.circle.fill")
        }
        .tint(.orange)
    }

    private func cancelSwipeAction(for dataset: Dataset) -> some View {
        Button(role: .destructive) {
            cancelDownload(for: dataset)
        } label: {
            SwiftUI.Label("Cancel", systemImage: "xmark.circle.fill")
        }
    }


    private func deleteSwipeAction(for dataset: Dataset) -> some View {
        Button(role: .destructive) {
            confirmDelete(dataset)
        } label: {
            SwiftUI.Label("Delete", systemImage: "trash.fill")
        }
    }

    private func retrySwipeAction(for dataset: Dataset) -> some View {
        Button {
            startDownload(for: dataset)
        } label: {
            SwiftUI.Label("Retry", systemImage: "arrow.clockwise")
        }
        .tint(.blue)
    }

    private func dismissErrorSwipeAction(for dataset: Dataset) -> some View {
        Button {
            dismissError(for: dataset)
        } label: {
            SwiftUI.Label("Dismiss", systemImage: "xmark.circle")
        }
        .tint(.gray)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Menu("Sort", systemImage: "arrow.up.arrow.down") { sortMenuContent }
                Button {
                    Task { await refreshDatasets() }
                } label: {
                    SwiftUI.Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing)
                #if DEBUG
                Button { initializeDefaultDatasets() } label: {
                    SwiftUI.Label("Add Defaults", systemImage: "plus.circle")
                }
                #endif
            } label: {
                SwiftUI.Label("Dataset options", systemImage: "ellipsis.circle")
            }
        }
    }

    @ViewBuilder
    private var sortMenuContent: some View {
        ForEach(SortOrder.allCases, id: \.self) { order in
            Button {
                sortOrder = order
            } label: {
                SwiftUI.Label(order.rawValue, systemImage: order.icon)
            }
            .disabled(sortOrder == order)
        }
    }

    private var deleteConfirmationButtons: some View {
        Group {
            Button("Delete", role: .destructive) {
                if let dataset = datasetToDelete {
                    deleteDataset(dataset)
                }
            }
            Button("Cancel", role: .cancel) {
                datasetToDelete = nil
            }
        }
    }

    // MARK: - Filtered & Sorted Datasets

    private var filteredDatasets: [Dataset] {
        let datasets = searchText.isEmpty
            ? allDatasets
            : allDatasets.filter { $0.name.localizedCaseInsensitiveContains(searchText) }

        return sortDatasets(datasets)
    }

    private func sortDatasets(_ datasets: [Dataset]) -> [Dataset] {
        switch sortOrder {
        case .name:
            return datasets.sorted { $0.name < $1.name }
        case .size:
            return datasets.sorted { $0.totalBytes > $1.totalBytes }
        case .status:
            return datasets.sorted { $0.downloadStatus.sortPriority < $1.downloadStatus.sortPriority }
        case .dateAdded:
            return datasets.sorted { $0.createdAt > $1.createdAt }
        }
    }

    private var availableDatasets: [Dataset] {
        filteredDatasets.filter { $0.downloadStatus == .notStarted }
    }

    private var downloadingDatasets: [Dataset] {
        filteredDatasets.filter {
            $0.downloadStatus == .downloading ||
            $0.downloadStatus == .processing ||
            $0.downloadStatus == .paused
        }
    }

    private var readyDatasets: [Dataset] {
        filteredDatasets.filter { $0.downloadStatus == .completed }
    }

    private var failedDatasets: [Dataset] {
        filteredDatasets.filter { $0.downloadStatus == .failed }
    }

    // MARK: - Actions

    private func toggleSection(_ type: SectionType) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if expandedSections.contains(type) {
                expandedSections.remove(type)
            } else {
                expandedSections.insert(type)
            }
        }
    }

    private func startDownload(for dataset: Dataset) {
        dataset.startDownload()
        // Note: In a full implementation, this would also trigger
        // the DownloadManager to enqueue download tasks for this dataset
    }

    private func pauseDownload(for dataset: Dataset) {
        dataset.pauseDownload()
    }

    private func cancelDownload(for dataset: Dataset) {
        dataset.pauseDownload()
        // Reset progress
        dataset.downloadedBytes = 0
        dataset.downloadedParts = 0
        dataset.statusRawValue = DownloadStatus.notStarted.rawValue
        
        // Cancel this dataset's unfinished parts. Completed parts are kept:
        // cancelTask deletes a completed part's zip from disk.
        let managerTasks = downloadManager.getTasksForDataset(dataset.name)
            .filter { $0.status != .completed }
        for task in managerTasks {
            downloadManager.cancelTask(task.id)
        }
    }

    private func pauseAllDownloads() {
        for dataset in downloadingDatasets {
            dataset.pauseDownload()
        }
        downloadManager.pauseAll()
    }

    private func retryAllFailed() {
        for dataset in failedDatasets {
            startDownload(for: dataset)
        }
    }

    private func confirmDelete(_ dataset: Dataset) {
        datasetToDelete = dataset
        showDeleteConfirmation = true
    }

    private func deleteDataset(_ dataset: Dataset) {
        // Clear selection if deleting selected dataset
        if selectedDataset == dataset {
            selectedDataset = nil
        }

        // Delete local files
        if dataset.hasLocalStorage {
            try? FileManager.default.removeItem(at: dataset.storageDirectory)
        }

        // Reset dataset to not started state (or delete from DB)
        dataset.statusRawValue = DownloadStatus.notStarted.rawValue
        dataset.downloadedBytes = 0
        dataset.downloadedParts = 0
        dataset.downloadedSamples = 0
        dataset.downloadStartedAt = nil
        dataset.downloadCompletedAt = nil
        dataset.lastError = nil

        datasetToDelete = nil
    }

    private func dismissError(for dataset: Dataset) {
        dataset.statusRawValue = DownloadStatus.notStarted.rawValue
        dataset.lastError = nil
    }

    private func refreshDatasets() async {
        isRefreshing = true
        // Simulate refresh delay
        try? await Task.sleep(for: .milliseconds(500))
        syncAllDatasets()
        isRefreshing = false
    }

    private func initializeDefaultDatasets() {
        // Check if datasets already exist
        let existingNames = Set(allDatasets.map { $0.name })

        // Create INCLUDE dataset if not exists
        if !existingNames.contains("INCLUDE") {
            let include = Dataset(
                name: "INCLUDE",
                type: .include,
                totalSamples: 15000,
                totalParts: 46,
                totalBytes: 50_000_000_000 // ~50 GB
            )
            modelContext.insert(include)
        }

        // Create ISL-CSLTR dataset if not exists
        if !existingNames.contains("ISL-CSLTR") {
            let islcsltr = Dataset(
                name: "ISL-CSLTR",
                type: .islcsltr,
                totalSamples: 5000,
                totalParts: 12,
                totalBytes: 10_000_000_000 // ~10 GB
            )
            modelContext.insert(islcsltr)
        }

        try? modelContext.save()
    }
    
    // MARK: - State Synchronization
    
    private func syncAllDatasets() {
        for dataset in allDatasets {
            let realStatus = downloadManager.getDatasetStatus(name: dataset.name)
            
            // If the manager says it's "notStarted" but we think it's "downloading"
            // AND we have files on disk, we might actually be "completed" 
            // but the manager just doesn't know about it (cold start case).
            // However, getDatasetStatus in Manager is supposed to handle this.
            
            // Critical fix: If dataset thinks it's downloading, but manager has recovered
            // and reports .notStarted, it means the download was lost/interrupted during restart.
            // But if it has local storage, maybe it's actually done.
            
            var effectiveStatus = realStatus
            
            if downloadManager.hasRecovered {
                // Scenario 1: UI says downloading, Manager says nothing -> Check disk
                if dataset.downloadStatus == .downloading && realStatus == .notStarted {
                    if dataset.hasLocalStorage {
                        effectiveStatus = .completed
                    } else {
                        effectiveStatus = .failed
                    }
                }
                
                // Scenario 2: UI says completed, Manager says nothing (tasks cleared) -> Keep completed if valid
                if dataset.downloadStatus == .completed && realStatus == .notStarted {
                    if dataset.hasLocalStorage {
                        effectiveStatus = .completed
                    } else {
                        effectiveStatus = .notStarted // Actually gone
                    }
                }
            } else {
                // Not recovered yet? Trust the persisted state until we know better
                // Don't overwrite existing status with .notStarted just because manager is empty
                if realStatus == .notStarted && dataset.downloadStatus != .notStarted {
                    effectiveStatus = dataset.downloadStatus
                }
            }

            // Only update if changed to avoid unnecessary re-renders/saves
            if dataset.downloadStatus != effectiveStatus {
                print("[UI] Syncing status for \(dataset.name): \(dataset.downloadStatus) -> \(effectiveStatus)")
                dataset.downloadStatus = effectiveStatus
            }
            
            // Update progress stats
            if dataset.downloadStatus == .downloading || dataset.downloadStatus == .paused {
                let stats = downloadManager.getDatasetProgress(name: dataset.name)
                dataset.updateProgress(downloadedBytes: stats.downloaded, totalBytes: stats.total)
                dataset.incrementDownloadedParts() // Approximate for now
            }
        }
    }
}

// MARK: - DownloadStatus Sort Priority Extension

private extension DownloadStatus {
    var sortPriority: Int {
        switch self {
        case .downloading: return 0
        case .processing: return 1
        case .paused: return 2
        case .failed: return 3
        case .notStarted: return 4
        case .completed: return 5
        }
    }
}

// MARK: - Previews

#Preview("Empty State") {
    NavigationStack {
        DatasetListView(selectedDataset: .constant(nil))
    }
    .modelContainer(for: Dataset.self, inMemory: true)
    .environment(DownloadManager())
}

#Preview("With Datasets") {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try! ModelContainer(for: Dataset.self, configurations: config)

    // Add preview datasets
    let datasets = Dataset.previewList
    for dataset in datasets {
        container.mainContext.insert(dataset)
    }

    return NavigationStack {
        DatasetListView(selectedDataset: .constant(nil))
    }
    .modelContainer(container)
    .environment(DownloadManager())
}

#Preview("Search Active") {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try! ModelContainer(for: Dataset.self, configurations: config)

    let include = Dataset.previewIncludeCompleted
    container.mainContext.insert(include)

    return NavigationStack {
        DatasetListView(selectedDataset: .constant(nil))
    }
    .modelContainer(container)
    .environment(DownloadManager())
}

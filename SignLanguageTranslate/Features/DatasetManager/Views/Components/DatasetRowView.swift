import SwiftUI

/// Compact source card with real progress, mono metadata and a quiet selected
/// surface. Download/delete context actions are retained from the dataset list.
struct DatasetRowView: View {

    // MARK: - Properties

    let dataset: Dataset
    var selected = false
    var localVideoCount: Int? = nil
    var onStartDownload: (() -> Void)?
    var onPauseDownload: (() -> Void)?
    var onCancelDownload: (() -> Void)?
    var onDeleteDataset: (() -> Void)?

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.sm) {
                Text(dataset.name).font(Typo.headline).foregroundStyle(Palette.textPrimary)
                Spacer(minLength: 0)
                Text(dataset.downloadStatus.displayName.uppercased())
                    .font(Typo.eyebrow)
                    .foregroundStyle(dataset.downloadStatus == .notStarted ? Palette.textTertiary : statusTint.color)
            }
            Text(dataset.datasetType.description)
                .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if dataset.downloadStatus == .downloading || dataset.downloadStatus == .paused {
                HStack {
                    Text("\(dataset.downloadedParts.formatted()) of \(dataset.totalParts.formatted()) parts")
                    Spacer(minLength: 0)
                    Text(dataset.downloadProgress, format: .percent.precision(.fractionLength(0)))
                }
                .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
                ProgressBar(value: dataset.downloadProgress, height: Metrics.progressBarHeightFine)
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(sampleCountText)
                Text(sizeText)
            }
            .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
        }
        .browserSelectionSurface(selected: selected)
        .contentShape(Rectangle())
        .contextMenu { contextMenuContent }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityHint("Double tap to view details")
    }

    // MARK: - Computed Properties

    private var statusTint: StateTint {
        switch dataset.downloadStatus {
        case .completed: return .complete
        case .downloading, .processing: return .active
        case .paused: return .queued
        case .failed: return .failed
        case .notStarted: return .idle
        }
    }

    private var sampleCountText: String {
        if dataset.downloadStatus == .completed {
            return localVideoCount.map { "\($0.formatted()) local clips" } ?? "\(dataset.downloadedSamples.formatted()) samples"
        } else if dataset.totalSamples > 0 {
            return "\(dataset.totalSamples.formatted()) samples"
        } else {
            return "Unknown samples"
        }
    }

    private var sizeText: String {
        switch dataset.downloadStatus {
        case .completed:
            return dataset.actualStorageUsed > 0 ? dataset.formattedActualStorage : "Size not recorded"
        case .downloading, .paused:
            return dataset.progressText
        case .notStarted, .failed, .processing:
            return dataset.totalBytes > 0 ? dataset.formattedTotalSize : "Not downloaded"
        }
    }

    private var accessibilityDescription: String {
        var description = "\(dataset.name) dataset, \(dataset.datasetType.displayName)"
        description += ", Status: \(dataset.downloadStatus.displayName)"

        if dataset.downloadStatus == .downloading {
            description += ", \(Int(dataset.downloadProgress * 100)) percent complete"
        } else if dataset.downloadStatus == .completed {
            description += ", \(sampleCountText)"
        }

        return description
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var contextMenuContent: some View {
        switch dataset.downloadStatus {
        case .notStarted, .failed:
            Button {
                onStartDownload?()
            } label: {
                SwiftUI.Label("Download", systemImage: "arrow.down.circle")
            }

        case .downloading:
            Button {
                onPauseDownload?()
            } label: {
                SwiftUI.Label("Pause", systemImage: "pause.circle")
            }

            Button(role: .destructive) {
                onCancelDownload?()
            } label: {
                SwiftUI.Label("Cancel", systemImage: "xmark.circle")
            }

        case .paused:
            Button {
                onStartDownload?()
            } label: {
                SwiftUI.Label("Resume", systemImage: "play.circle")
            }

            Button(role: .destructive) {
                onCancelDownload?()
            } label: {
                SwiftUI.Label("Cancel", systemImage: "xmark.circle")
            }

        case .completed:
            Button(role: .destructive) {
                onDeleteDataset?()
            } label: {
                SwiftUI.Label("Delete", systemImage: "trash")
            }

        case .processing:
            // No actions available during processing
            EmptyView()
        }

        Divider()

        Button {
            // Show in Finder action would go here
        } label: {
            SwiftUI.Label("Show in Finder", systemImage: "folder")
        }
        .disabled(!dataset.hasLocalStorage)
    }
}

// MARK: - Previews

#Preview("Not Started") {
    List {
        DatasetRowView(dataset: .previewIncludeNotStarted)
        DatasetRowView(dataset: .previewISLCSLTR)
    }
    .listStyle(.insetGrouped)
}

#Preview("Downloading") {
    List {
        DatasetRowView(dataset: .previewIncludeDownloading)
    }
    .listStyle(.insetGrouped)
}

#Preview("Completed") {
    List {
        DatasetRowView(dataset: .previewIncludeCompleted)
    }
    .listStyle(.insetGrouped)
}

#Preview("Paused") {
    List {
        DatasetRowView(dataset: .previewPaused)
    }
    .listStyle(.insetGrouped)
}

#Preview("Failed") {
    List {
        DatasetRowView(dataset: .previewFailed)
    }
    .listStyle(.insetGrouped)
}

#Preview("All States") {
    List {
        DatasetRowView(dataset: .previewIncludeNotStarted)
        DatasetRowView(dataset: .previewIncludeDownloading)
        DatasetRowView(dataset: .previewPaused)
        DatasetRowView(dataset: .previewIncludeCompleted)
        DatasetRowView(dataset: .previewFailed)
        DatasetRowView(dataset: .previewISLCSLTR)
    }
    .listStyle(.insetGrouped)
}

#Preview("With Actions") {
    List {
        DatasetRowView(
            dataset: .previewIncludeNotStarted,
            onStartDownload: { print("Start download") },
            onPauseDownload: { print("Pause download") },
            onCancelDownload: { print("Cancel download") },
            onDeleteDataset: { print("Delete dataset") }
        )
    }
    .listStyle(.insetGrouped)
}

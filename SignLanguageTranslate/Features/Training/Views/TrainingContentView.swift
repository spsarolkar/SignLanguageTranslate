import SwiftUI
import SwiftData

/// Source selection only; the training workspace retains its own lifecycle.
struct TrainingContentView: View {
    @Query(filter: #Predicate<Dataset> { $0.downloadedParts > 0 }, sort: \Dataset.name)
    private var availableDatasets: [Dataset]
    @Query private var videos: [VideoSample]
    @Binding var selectedDataset: Dataset?
    var onShowWorkspace: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.lg) {
                Button(action: onShowWorkspace) {
                    VStack(alignment: .leading, spacing: Spacing.sm) {
                        Text("Motion experiments").font(Typo.headline).foregroundStyle(Palette.textPrimary)
                        Text("Open the persistent queue with synthetic inputs.")
                            .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget, alignment: .leading)
                    .browserSelectionSurface(selected: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open motion experiment workspace")
                SectionHeader(eyebrow: "Training source")
                Text("Choose local data for your next run.")
                    .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                if availableDatasets.isEmpty {
                    ContentUnavailableView("No Datasets Available", systemImage: "folder.badge.questionmark",
                        description: Text("Download a dataset first to enable training."))
                }
                ForEach(availableDatasets) { dataset in
                    Button { selectedDataset = dataset; onShowWorkspace() } label: {
                        TrainingDatasetRow(dataset: dataset,
                            videoCount: videos.lazy.filter { $0.datasetName == dataset.name }.count,
                            selected: selectedDataset?.id == dataset.id)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(Spacing.lg)
        }
        .background(Palette.chrome)
        .navigationTitle("Training")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TrainingDatasetRow: View {
    let dataset: Dataset
    let videoCount: Int
    var selected = false
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: "folder").foregroundStyle(Palette.accent)
                Text(dataset.name).font(Typo.headline).foregroundStyle(Palette.textPrimary)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.accent) }
            }
            Text("\(videoCount.formatted()) local clips")
                .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
            Text("\(dataset.downloadedParts.formatted()) downloaded parts")
                .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
        }
        .browserSelectionSurface(selected: selected)
    }
}

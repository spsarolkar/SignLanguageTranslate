import SwiftUI

/// Sidebar view displaying navigation sections with icons and badges.
struct SidebarView: View {
    @Binding var selectedSection: NavigationSection?
    let activeDownloadCount: Int

    @State private var preflight = SystemPreflight()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("Sign Language").font(Typo.headline).foregroundStyle(Palette.textPrimary)
                    Text("TRAINING STUDIO").font(Typo.eyebrow)
                        .tracking(Tracking.eyebrow).foregroundStyle(Palette.textTertiary)
                }
                .padding(.vertical, Spacing.md)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    SectionHeader(eyebrow: "Workspace")
                    ForEach(NavigationSection.allCases) { section in
                        Button { selectedSection = section } label: {
                            HStack(spacing: Spacing.sm) {
                                Image(systemName: section.icon)
                                    .frame(width: Metrics.navigationIconWidth)
                                Text(section.rawValue).font(Typo.control)
                                Spacer(minLength: 0)
                                if section == .downloads && activeDownloadCount > 0 { downloadBadge }
                            }
                            .foregroundStyle(selectedSection == section ? Palette.accent : Palette.textSecondary)
                            .browserSelectionSurface(selected: selectedSection == section)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(accessibilityLabelText(for: section))
                    }
                }
            }
            .padding(Spacing.md)
        }
        .background(Palette.chrome)
        .safeAreaInset(edge: .bottom) { storageFooter }
        .task { preflight.refreshStorage() }
        .onChange(of: activeDownloadCount) { preflight.refreshStorage() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Storage Footer

    /// Free space on the app's volume, read from the system. Amber below the
    /// space an INCLUDE download needs (zips plus extracted videos).
    @ViewBuilder
    private var storageFooter: some View {
        if let free = preflight.freeBytes, let total = preflight.totalCapacityBytes, total > 0 {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("STORAGE").font(Typo.eyebrow).tracking(Tracking.eyebrow)
                    .foregroundStyle(Palette.textTertiary)
                Text("\(FileManager.formattedSize(free)) free")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
                ProgressBar(value: 1 - Double(free) / Double(total),
                            height: Metrics.progressBarHeightFine,
                            tint: free < INCLUDEManifest.requiredFreeSpace ? Palette.warning : Palette.textQuaternary)
                Text("of \(FileManager.formattedSize(total))")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, Spacing.xl)
            .padding(.bottom, Spacing.xl)
        }
    }

    // MARK: - Download Badge

    private var downloadBadge: some View {
        Text(activeDownloadCount.formatted())
            .font(Typo.monoCaption)
            .foregroundStyle(StateTint.active.color)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(StateTint.active.fill, in: Capsule())
            .accessibilityLabel("\(activeDownloadCount) active downloads")
    }

    private func accessibilityLabelText(for section: NavigationSection) -> String {
        var label = section.rawValue
        if section == .downloads && activeDownloadCount > 0 {
            label += ", \(activeDownloadCount) active"
        }
        return label
    }
}

// MARK: - Previews

#Preview("Sidebar - No Downloads") {
    NavigationStack {
        SidebarView(
            selectedSection: .constant(.datasets),
            activeDownloadCount: 0
        )
    }
}

#Preview("Sidebar - With Downloads") {
    NavigationStack {
        SidebarView(
            selectedSection: .constant(.downloads),
            activeDownloadCount: 3
        )
    }
}

#Preview("Sidebar - Many Downloads") {
    NavigationStack {
        SidebarView(
            selectedSection: .constant(.downloads),
            activeDownloadCount: 25
        )
    }
}

import XCTest
import SwiftUI
import SwiftData
@testable import SignLanguageTranslate

final class NavigationLayoutTests: XCTestCase {
    // Production owns these for the app lifetime. Keep the same lifetime here:
    // iOS 26.2 / Xcode 27's isolated-deinit runtime crashes if a fixture creates
    // and releases an ExtractionProgressTracker with each hosted view.
    @MainActor private static let extraction = ExtractionProgressTracker()
    @MainActor private static let batchExtraction = BatchExtractionService()
    @MainActor private static let downloads = DownloadManager()

    @MainActor
    func test_portraitBrowseSelectionAndRotationNeverLoseAccessToSources() {
        var presentation = NavigationPresentation()
        presentation.resize(to: 834)
        XCTAssertEqual(presentation.visibility, .detailOnly)
        presentation.browse()
        XCTAssertEqual(presentation.visibility, .doubleColumn)
        XCTAssertEqual(presentation.compactColumn, .content)
        presentation.showWorkspace()
        XCTAssertEqual(presentation.visibility, .detailOnly)
        // Rendering a new width must already use its visibility before the
        // onChange callback commits state, or UIKit can reopen both sidebars.
        XCTAssertEqual(presentation.adapting(to: 1194).visibility, .doubleColumn)
        presentation.resize(to: 1194)
        XCTAssertEqual(presentation.visibility, .doubleColumn)
        presentation.showWorkspace()
        XCTAssertEqual(presentation.visibility, .doubleColumn)
        presentation.resize(to: 1366)
        XCTAssertEqual(presentation.visibility, .all)
        presentation.showWorkspace()
        XCTAssertEqual(presentation.visibility, .all)
        presentation.resize(to: 390)
        presentation.selectSection()
        XCTAssertEqual(presentation.compactColumn, .content)
        presentation.showWorkspace()
        XCTAssertEqual(presentation.compactColumn, .detail)
    }

    @MainActor
    func test_widthChangesWithinLayoutPreserveUserRevealChoice() {
        var presentation = NavigationPresentation()
        presentation.resize(to: 834)
        presentation.browse()
        presentation.resize(to: 820)
        XCTAssertEqual(presentation.visibility, .doubleColumn)
        presentation.resize(to: 1194)
        presentation.visibility = .all // System app-navigation reveal.
        presentation.resize(to: 1180)
        XCTAssertEqual(presentation.visibility, .all)
    }

    /// Native hosting captures exercise actual Lists and NavigationSplitView,
    /// unlike ImageRenderer, which omits UIKit-backed navigation chrome.
    @MainActor
    func test_hostedNavigationLayouts() async throws {
        #if targetEnvironment(simulator)
        let persistence = PersistenceController(inMemory: true)
        let dataset = Dataset(name: "INCLUDE", type: .include)
        dataset.downloadedParts = 44
        dataset.totalParts = 44
        dataset.totalSamples = 2
        dataset.downloadStatus = .completed
        // Deliberately leave stale dataset counters at zero.
        persistence.mainContext.insert(dataset)
        for index in 0..<2 {
            let clip = VideoSample(localPath: "INCLUDE/Animals/Dog/\(index).mp4", datasetName: dataset.name)
            persistence.mainContext.insert(clip)
        }
        try persistence.mainContext.save()
        let manager = Self.downloads
        for (section, size, name) in [
            (NavigationSection.training, CGSize(width: 1194, height: 834), "training-landscape"),
            (.training, CGSize(width: 834, height: 1194), "training-portrait"),
            (.training, CGSize(width: 390, height: 844), "training-compact"),
            (.pipeline, CGSize(width: 1194, height: 834), "pipeline-landscape"),
            (.datasets, CGSize(width: 1366, height: 1024), "datasets-wide"),
            (.settings, CGSize(width: 834, height: 1194), "settings-portrait"),
            (.pipeline, CGSize(width: 834, height: 1194), "pipeline-portrait"),
            (.downloads, CGSize(width: 390, height: 844), "downloads-compact")
        ] {
            let navigation = NavigationState(section: section)
            navigation.selectPipelineDataset(dataset)
            // Leave training unselected: the empty workspace must still offer Browse.
            let view = MainNavigationView(navigation: navigation)
                .modelContainer(persistence.container)
                .environment(manager)
                .environment(Self.extraction)
                .environmentObject(Self.batchExtraction)
                .preferredColorScheme(.dark)
            let host = UIHostingController(rootView: view)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let previousWindow = scene.windows.first(where: \.isKeyWindow)
            let window = UIWindow(windowScene: scene)
            // A child host keeps the requested viewport; UIWindow's root view
            // otherwise expands back to the Simulator screen's orientation.
            let container = UIViewController()
            window.rootViewController = container
            container.addChild(host)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
            host.traitOverrides.horizontalSizeClass = size.width < 600 ? .compact : .regular
            window.overrideUserInterfaceStyle = .dark
            window.makeKeyAndVisible()
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(900))
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 1000)
            XCTAssertEqual(host.view.bounds.size, size)
            if name == "pipeline-landscape" || name == "pipeline-portrait" {
                let rotated = CGSize(width: size.height, height: size.width)
                host.view.frame = CGRect(origin: .zero, size: rotated)
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(900))
                // Flush the first native layout before capturing its settled
                // frame; display-mode callbacks can enqueue a main-actor update.
                _ = UIGraphicsImageRenderer(size: rotated).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                await Task.yield()
                try await Task.sleep(for: .milliseconds(200))
                let image = UIGraphicsImageRenderer(size: rotated).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                let rotatedCapture = XCTAttachment(image: image)
                rotatedCapture.name = "\(name)-after-resize"
                rotatedCapture.lifetime = .keepAlways
                add(rotatedCapture)
                XCTAssertEqual(host.view.bounds.size, rotated)
                XCTAssertEqual(navigation.pipelineDataset?.id, dataset.id)
            }
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        #else
        throw XCTSkip("Hosted layout captures run on Simulator; no device app data is used")
        #endif
    }
}

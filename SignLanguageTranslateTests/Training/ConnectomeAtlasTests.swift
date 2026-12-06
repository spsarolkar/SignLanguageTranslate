import XCTest
import simd
import SwiftUI
import MetalKit
import CryptoKit
@testable import SignLanguageTranslate

final class ConnectomeAtlasTests: XCTestCase {
    func testSWCUsesPhysicalUnitsWithoutInventingSoma() throws {
        let skeleton = try ConnectomeSWC.parse(Data("1 3 1000 2000 3000 1 -1\n2 3 2000 2000 3000 1 1\n".utf8))
        XCTAssertEqual(skeleton.segments.count, 1)
        XCTAssertEqual(skeleton.segments[0].a, SIMD3<Float>(8,16,24))
        XCTAssertEqual(skeleton.segments[0].b, SIMD3<Float>(16,16,24))
        XCTAssertEqual(skeleton.anchor, SIMD3<Float>(12,16,24))
    }
    func testSWCRejectsCyclesUnknownParentsAndUnboundedInput() {
        for value in ["1 3 nan 0 0 1 -1", "1 3 0 0 0 1 2", "1 3 0 0 0 1 2\n2 3 1 0 0 1 1", "1 3 0 0 0 1 -1\n1 3 1 0 0 1 1"] {
            XCTAssertThrowsError(try ConnectomeSWC.parse(Data(value.utf8)))
        }
        XCTAssertThrowsError(try ConnectomeSWC.parse(Data("1 3 0 0 0 1 -1\n2 3 2 0 0 1 1".utf8), maxVertices: 1))
    }
    func testCatalogueRetainsEveryStringIDAndMissingSoma() throws {
        let catalogue = try ConnectomeAtlasCatalogue.load()
        XCTAssertEqual(catalogue.cells.count, 211577)
        XCTAssertEqual(catalogue.cells.filter(\.isTracedClassified).count,164606)
        XCTAssertNil(catalogue.cell("23321")?.soma)
        XCTAssertEqual(catalogue.cell("23321")?.type,"L2")
        XCTAssertEqual(catalogue.cell("78556")?.soma, SIMD3<Float>(176.896,286.376,347.736))
        XCTAssertEqual(Set(catalogue.cells.map(\.id)).count,catalogue.cells.count)
    }
    func testModelMembershipIsExactAndIndependentOfMissingPositions() throws {
        let graph = try VisualSNNGraph.bundled()
        let selection = AtlasModelSelection(graph: graph, arm: .connectome)
        XCTAssertEqual(selection.roles.count,560)
        XCTAssertEqual(selection.roles.values.filter { $0 == .input }.count,111)
        XCTAssertEqual(selection.roles.values.filter { $0 == .output }.count,50)
        XCTAssertEqual(selection.roles["23321"],.input)
        XCTAssertNil(selection.roles["not-a-cell"])
    }
}

extension ConnectomeAtlasTests {
    func testOfflineCacheRejectsTamperingAndInvalidIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConnectomeAtlasStore(root: root)
        do { _ = try await store.skeleton(bodyID: "../bad", allowNetwork: false); XCTFail("Invalid ID accepted") } catch {}
        do { _ = try await store.skeleton(bodyID: "23321", allowNetwork: false); XCTFail("Uncached geometry accepted") } catch {}
        let skeletonDirectory = root.appendingPathComponent("skeletons")
        try FileManager.default.createDirectory(at: skeletonDirectory, withIntermediateDirectories: true)
        let path = skeletonDirectory.appendingPathComponent("23321.swc")
        try Data("1 3 0 0 0 1 -1\n2 3 1000 0 0 1 1\n".utf8).write(to: path)
        try Data(String(repeating: "0", count: 64).utf8).write(to: path.appendingPathExtension("sha256"))
        do { _ = try await store.skeleton(bodyID: "23321", allowNetwork: false); XCTFail("Corrupt cache accepted") } catch {}
        let stats = try await store.cacheStatistics()
        XCTAssertEqual(stats.skeletonCount,0)
    }
    func testPackRejectsTraversalAndMissingPackIsExplicit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pack = root.appendingPathComponent("fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        let store = ConnectomeAtlasStore(root: root.appendingPathComponent("atlas"))
        do { _ = try await store.neighbours(bodyID: "23321"); XCTFail("Absent pack reported as empty graph") } catch { XCTAssertTrue(error.localizedDescription.contains("not installed")) }
        let manifest = "{\"version\":1,\"dataset\":\"male-cns:v1.0\",\"bucketCount\":1,\"sourceSHA256\":[],\"files\":[{\"name\":\"../escape.json\",\"bytes\":1,\"sha256\":\"bad\"}]}"
        try Data(manifest.utf8).write(to: pack.appendingPathComponent("manifest.json"))
        do { try await store.importPack(from: pack); XCTFail("Traversal pack imported") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.json").path))
    }
}

extension ConnectomeAtlasTests {
    func testCameraFocusAndPickingUseSameProjection() throws {
        var camera = AtlasCamera()
        camera.focus(points:[SIMD3<Float>(0,0,0),SIMD3<Float>(100,100,100)])
        let center = camera.project(SIMD3<Float>(50,50,50), size: CGSize(width:400,height:300))
        XCTAssertEqual(center.x,200,accuracy:0.01); XCTAssertEqual(center.y,150,accuracy:0.01)
        let point = SIMD3<Float>(75,20,40)
        let projected = camera.project(point,size:CGSize(width:400,height:300))
        XCTAssertEqual(camera.pick(at:projected,anchors:[("known",point)],size:CGSize(width:400,height:300)),"known")
        camera.yaw += 1
        XCTAssertNotEqual(camera.project(point,size:CGSize(width:400,height:300)),projected)
        XCTAssertNil(camera.pick(at:CGPoint(x:-100,y:-100),anchors:[("known",point)],size:CGSize(width:400,height:300)))
    }
    func testPinnedGeometryContainsActualModelSkeletons() throws {
        let graph = try VisualSNNGraph.bundled()
        let geometry = try AtlasPinnedGeometry.load(graph:graph)
        XCTAssertEqual(geometry.count,560)
        XCTAssertGreaterThan(try XCTUnwrap(geometry["23321"]).segments.count,0)
        XCTAssertLessThanOrEqual(geometry.values.reduce(0) { $0 + $1.segments.count },560*192)
    }
}

extension ConnectomeAtlasTests {
    @MainActor func testNativeExplorerRendersLoadedGeometryAtAdaptiveWidths() async throws {
        #if targetEnvironment(simulator)
        let graph = try VisualSNNGraph.bundled()
        let selection = AtlasModelSelection(graph:graph,arm:.connectome)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for width in [360.0,760.0] {
            let window = UIWindow(windowScene:scene)
            let controller = UIHostingController(rootView:ScrollView { ConnectomeAtlasView(selection:selection,workerActive:false).padding(Spacing.lg) }.frame(width:width,height:1200).preferredColorScheme(.dark))
            window.rootViewController = controller; window.frame = CGRect(x:0,y:0,width:width,height:1200); window.isHidden = false
            controller.view.frame = window.bounds;controller.view.layoutIfNeeded()
            func metalView(_ view: UIView) -> MTKView? {
                if let metal = view as? MTKView { return metal }
                return view.subviews.compactMap { metalView($0) }.first
            }
            for _ in 0..<200 where metalView(controller.view) == nil { try await Task.sleep(for:.milliseconds(100)) }
            let metal = try XCTUnwrap(metalView(controller.view), "Atlas never reached loaded geometry")
            metal.setNeedsDisplay(); try await Task.sleep(for:.milliseconds(200))
            controller.view.layoutIfNeeded()
            let renderer = UIGraphicsImageRenderer(size:controller.view.bounds.size)
            let image = renderer.image { _ in controller.view.drawHierarchy(in:controller.view.bounds,afterScreenUpdates:true) }
            XCTAssertEqual(image.size.width,width,accuracy:1)
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("slt-atlas-native-\(Int(width)).png")
            try XCTUnwrap(image.pngData()).write(to:path)
            print("Atlas native capture: \(path.path)")
            window.isHidden = true;window.rootViewController = nil
        }
        #else
        throw XCTSkip("Native captures run on Simulator; physical gesture checks remain separate.")
        #endif
    }
}

extension ConnectomeAtlasTests {
    func testCustomPackRootAndFailedReplacementRemainIsolated() async throws {
        let outer = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = outer.appendingPathComponent("ConnectomeAtlas"),source = outer.appendingPathComponent("source")
        let defaultRoot = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("ConnectomeAtlas")
        // The old basename heuristic could escape this explicit test root.
        guard !FileManager.default.fileExists(atPath:defaultRoot.path) else { throw XCTSkip("An existing atlas pack must not be replaced by this isolated regression.") }
        defer { try? FileManager.default.removeItem(at:outer);try? FileManager.default.removeItem(at:defaultRoot) }
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        let chunk = Data("{\"1\":[[\"2\",7,\"out\"]]}".utf8)
        let hash = SHA256.hash(data:chunk).map { String(format:"%02x",$0) }.joined()
        let manifest: [String:Any] = ["version":1,"dataset":"male-cns:v1.0","bucketCount":1,"sourceSHA256":["2177e246113e4cfbf1e7772ec37c6da1955ff22e8063d0b1f833101f99a9a3b2","e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1"],"files":[["name":"0.json","bytes":chunk.count,"sha256":hash]]]
        try chunk.write(to:source.appendingPathComponent("0.json"));try JSONSerialization.data(withJSONObject:manifest).write(to:source.appendingPathComponent("manifest.json"))
        let store = ConnectomeAtlasStore(root:root)
        try await store.importPack(from:source)
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("packs/active-pack").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:defaultRoot.path))
        let before = try await store.neighbours(bodyID:"1")
        XCTAssertEqual(before.first?.id,"2");XCTAssertEqual(before.first?.weight,7)
        try Data("bad".utf8).write(to:source.appendingPathComponent("0.json"))
        do { try await store.importPack(from:source);XCTFail("Corrupt replacement accepted") } catch {}
        let after = try await store.neighbours(bodyID:"1");XCTAssertEqual(after.first?.weight,7)
    }
}

extension ConnectomeAtlasTests {
    func testCentralGeometryCoversExactExpandedMembership() throws {
        let graph = try VisualSNNGraph.bundled(version:2)
        let geometry = try AtlasPinnedGeometry.load(graph:graph)
        XCTAssertEqual(Set(geometry.keys),Set(graph.nodes.map(\.bodyId)))
        XCTAssertTrue(graph.outputIndices.allSatisfy { geometry[graph.nodes[$0].bodyId] != nil })
    }
}

extension ConnectomeAtlasTests {
    func testUnchangedAtlasStateDoesNotScheduleIdleRendering() {
        var state = AtlasRenderState(),camera = AtlasCamera();let id = UUID()
        XCTAssertTrue(state.update(sceneID:id,camera:camera))
        XCTAssertFalse(state.update(sceneID:id,camera:camera))
        camera.yaw = 0.2
        XCTAssertTrue(state.update(sceneID:id,camera:camera))
        XCTAssertFalse(state.update(sceneID:id,camera:camera))
        XCTAssertTrue(state.update(sceneID:UUID(),camera:camera))
    }
}

extension ConnectomeAtlasTests {
    func testInputInspectorUsesEncoderCoordinatesRatherThanInventedSoma() throws {
        let selection = AtlasModelSelection(graph:try VisualSNNGraph.bundled(),arm:.connectome)
        let sample = try XCTUnwrap(selection.inputSampling["23321"])
        XCTAssertEqual(sample.column,SIMD2<Int32>(21,21))
        XCTAssertEqual(sample.coordinate.x,1.5,accuracy:1e-6)
        XCTAssertEqual(sample.coordinate.y,-0.21650635,accuracy:1e-6)
        XCTAssertNil(try ConnectomeAtlasCatalogue.load().cell("23321")?.soma)
    }
    func testSkeletonInspectorRetainsPerObjectSourceFingerprint() throws {
        let graph = try VisualSNNGraph.bundled(),geometry = try AtlasPinnedGeometry.load(graph:graph)
        let skeleton = try XCTUnwrap(geometry["23321"])
        XCTAssertEqual(skeleton.sourceSHA256?.count,64)
        XCTAssertTrue(skeleton.sourceURL?.hasSuffix("/23321.swc") == true)
    }
}

extension ConnectomeAtlasTests {
    func testSelectedNeuronGetsVisibleHighlightBeforeNetworkDetailLoads() throws {
        let graph = try VisualSNNGraph.bundled(),catalogue = try ConnectomeAtlasCatalogue.load()
        let colors = [SIMD4<Float>(repeating:0),SIMD4<Float>(repeating:0.1),SIMD4<Float>(repeating:0.2),SIMD4<Float>(repeating:0.3),SIMD4<Float>(repeating:0.8),SIMD4<Float>(repeating:0.1)]
        let point = try XCTUnwrap(catalogue.cell("78556")?.soma)
        let scene = AtlasScene.make(catalogue:catalogue,selection:AtlasModelSelection(graph:graph,arm:.connectome),geometry:[:],detail:nil,isolate:false,brainOnly:false,overlay:false,colors:colors,selectedID:"78556")
        XCTAssertEqual(scene.points.first { SIMD3($0.position.x,$0.position.y,$0.position.z) == point }?.color,colors[4])
    }
}

extension ConnectomeAtlasTests {
    func testCacheBudgetEvictsOldestAllocatedFilesBeforeReportingUsage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),directory = root.appendingPathComponent("skeletons")
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let data = Data("1 3 1000 2000 3000 1 -1\n2 3 2000 2000 3000 1 1\n".utf8)
        let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        for (id,date) in [("1",Date(timeIntervalSince1970:100)),("2",Date(timeIntervalSince1970:200))] {
            let file = directory.appendingPathComponent(id+".swc")
            try data.write(to:file);try Data(hash.utf8).write(to:file.appendingPathExtension("sha256"))
            try FileManager.default.setAttributes([.modificationDate:date],ofItemAtPath:file.path)
        }
        let retained = directory.appendingPathComponent("2.swc")
        let budget = (try retained.resourceValues(forKeys:[.totalFileAllocatedSizeKey]).totalFileAllocatedSize ?? data.count) + (try retained.appendingPathExtension("sha256").resourceValues(forKeys:[.totalFileAllocatedSizeKey]).totalFileAllocatedSize ?? 64)
        let store = ConnectomeAtlasStore(root:root,cacheBudget:budget)
        let stats = try await store.cacheStatistics()
        XCTAssertEqual(stats.skeletonCount,1);XCTAssertLessThanOrEqual(stats.bytes,budget)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("1.swc").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:retained.path))
        _ = try await store.skeleton(bodyID:"2",allowNetwork:false)
    }
}

extension ConnectomeAtlasTests {
    func testTopologySwitchesHaveDistinctExplorerIdentities() throws {
        let graph = try VisualSNNGraph.bundled()
        let identities = SNNArm.allCases.map { AtlasModelSelection(graph:graph,arm:$0).identity }
        XCTAssertEqual(Set(identities).count,3)
    }
}

extension ConnectomeAtlasTests {
    func testSWCRejectsCommentLineBombAndOversizedTokenRowBeforeVertexAllocation() {
        let comments = String(repeating:"# comment\n",count:5000)+"1 3 0 0 0 1 -1\n2 3 1 0 0 1 1\n"
        XCTAssertThrowsError(try ConnectomeSWC.parse(Data(comments.utf8),maxVertices:2))
        let row = "1"+String(repeating:" ",count:600)+"3 0 0 0 1 -1\n"
        XCTAssertThrowsError(try ConnectomeSWC.parse(Data(row.utf8)))
    }
    private func makeAtlasPack(at url:URL,chunks:[String]) throws {
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        var files: [[String:Any]] = []
        for (index,text) in chunks.enumerated() {
            let data = Data(text.utf8),name = "\(index).json"
            try data.write(to:url.appendingPathComponent(name))
            files.append(["name":name,"bytes":data.count,"sha256":SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()])
        }
        let manifest: [String:Any] = ["version":1,"dataset":"male-cns:v1.0","bucketCount":chunks.count,"sourceSHA256":["2177e246113e4cfbf1e7772ec37c6da1955ff22e8063d0b1f833101f99a9a3b2","e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1"],"files":files]
        try JSONSerialization.data(withJSONObject:manifest).write(to:url.appendingPathComponent("manifest.json"))
    }
    func testMatchingChecksumsCannotPublishMalformedPackOverWorkingPointer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let source = root.appendingPathComponent("source"),storeRoot = root.appendingPathComponent("store")
        try makeAtlasPack(at:source,chunks:[#"{"1":[["2",7,"out"]]}"#])
        let store = ConnectomeAtlasStore(root:storeRoot);try await store.importPack(from:source)
        let marker = storeRoot.appendingPathComponent("packs/active-pack"),previous = try Data(contentsOf:marker)
        for chunks in [["null"],[#"{"1":[["bad",1,"out"]]}"#],[#"{"1":[["2",0,"out"]]}"#],[#"{"1":[["2",true,"out"]]}"#],[#"{"1":[["2",1.5,"out"]]}"#],[#"{"1":[["2",1,"sideways"]]}"#],[#"{"1":[["2",1,"out"]]}"#,"{}"]] {
            let replacement = root.appendingPathComponent(UUID().uuidString)
            try makeAtlasPack(at:replacement,chunks:chunks)
            do { try await store.importPack(from:replacement);XCTFail("Self-checksummed malformed pack was published") } catch {}
            XCTAssertEqual(try Data(contentsOf:marker),previous)
            let neighbours = try await store.neighbours(bodyID:"1");XCTAssertEqual(neighbours.first?.weight,7)
        }
    }
    @MainActor func testActiveAtlasRequestsAreCancelledTogetherAtTrainingBoundary() async throws {
        let requests = AtlasRequestLifetime();defer { requests.cancelAll() };var detailStarted = false,importStarted = false,detailCancelled = false,importCancelled = false
        requests.replaceDetail {
            detailStarted = true;try? await Task.sleep(for:.seconds(60));detailCancelled = Task.isCancelled
        }
        requests.replaceImport {
            importStarted = true;try? await Task.sleep(for:.seconds(60));importCancelled = Task.isCancelled
        }
        for _ in 0..<100 where !detailStarted || !importStarted { try await Task.sleep(for:.milliseconds(1)) }
        XCTAssertTrue(detailStarted && importStarted)
        requests.cancelAll()
        for _ in 0..<100 where !detailCancelled || !importCancelled { try await Task.sleep(for:.milliseconds(1)) }
        XCTAssertTrue(detailCancelled && importCancelled)
    }
    @MainActor func testMountedArchitectureUpdatesWhenItsWorkerStarts() async throws {
        #if targetEnvironment(simulator)
        let graph = try VisualSNNGraph.bundled(),lifecycle = TrainingWorkerLifecycle()
        var config = TrainingConfig.default;config.family = .visualSNN;config.batchSize = 2;config.augmentData = false
        let manager = TrainingSessionManager(config:config,workerLifecycle:lifecycle)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene:scene)
        let host = UIHostingController(rootView:VisualSNNArchitectureView(arm:"connectome",training:config,previewGraph:graph,manager:manager).frame(width:760).fixedSize(horizontal:false,vertical:true))
        window.rootViewController = host;window.isHidden = false
        defer { lifecycle.stop();window.isHidden = true;window.rootViewController = nil }
        func metal(_ view:UIView) -> MTKView? { if let value = view as? MTKView { return value };return view.subviews.compactMap { metal($0) }.first }
        for _ in 0..<200 where metal(host.view) == nil { try await Task.sleep(for:.milliseconds(100)) }
        XCTAssertNotNil(metal(host.view));try await Task.sleep(for:.milliseconds(200))
        let before = host.sizeThatFits(in:CGSize(width:760,height:20000)).height
        lifecycle.start { while !lifecycle.isStopping { try? await Task.sleep(for:.milliseconds(20)) } }
        manager.pauseTraining()
        XCTAssertTrue(manager.hasLiveWorker)
        try await Task.sleep(for:.milliseconds(250))
        let after = host.sizeThatFits(in:CGSize(width:760,height:20000)).height
        XCTAssertGreaterThan(after,before,"Mounted explorer did not render its active-training gate")
        #else
        throw XCTSkip("Mounted observation/layout regression runs on Simulator.")
        #endif
    }
}

import XCTest
import MLX
import MLXNN
import SwiftData
import SwiftUI
import MetalKit
@testable import SignLanguageTranslate

@MainActor final class VisualCentralSNNTests: XCTestCase {
    func testVersionTwoIsAdditiveAndPinsCentralReadout() throws {
        var training = TrainingConfig.default; training.family = .visualSNN; training.batchSize = 8
        training.augmentData = false; training.lossFunction = .contrastive
        XCTAssertEqual(try VisualSNNConfig.effective(training:training).version,1)
        training.visualSNNVersion = 2
        let config = try VisualSNNConfig.effective(training:training)
        XCTAssertEqual(config.version,2)
        let graph = try config.graph()
        XCTAssertGreaterThan(graph.count,560)
        XCTAssertTrue(graph.outputIndices.allSatisfy { graph.nodes[$0].superclass == "cb_intrinsic" })
        let base = try VisualSNNGraph.bundled()
        XCTAssertEqual(graph.inputIndices.map { graph.nodes[$0].bodyId },base.inputIndices.map { base.nodes[$0].bodyId })
        var corrupt = config; corrupt.graphArtifactSHA256 = VisualSNNGraph.artifactSHA256
        XCTAssertThrowsError(try corrupt.validate())
        let roundtrip = try JSONDecoder().decode(TrainingConfig.self,from:JSONEncoder().encode(training))
        XCTAssertEqual(roundtrip.visualSNNVersion,2)
    }
    func testV2FamilyCannotMasqueradeAsV1Checkpoint() throws {
        var training = TrainingConfig.default; training.family = .visualSNN;training.batchSize = 2;training.augmentData = false;training.visualSNNVersion = 2
        let config = try VisualSNNConfig.effective(training:training)
        var spec = CheckpointModelSpecification(config:nil,classNames:["A","B"],family:"visual-snn-v2",visualSNNConfig:config)
        spec.targetContract = TrainingEvaluationPolicy.targetContract;spec.evaluationContract = TrainingEvaluationPolicy.evaluationContract
        XCTAssertEqual(try spec.validatedVisualSNNConfig().version,2)
        var wrong = CheckpointModelSpecification(config:nil,classNames:["A","B"],family:"visual-snn-v1",visualSNNConfig:config)
        wrong.targetContract = spec.targetContract;wrong.evaluationContract = spec.evaluationContract
        XCTAssertThrowsError(try wrong.validatedVisualSNNConfig())
    }
}

extension VisualCentralSNNTests {
    func testGraphBindingRejectsV1WithV2ConfigBeforeGPUAllocation() throws {
        var training = TrainingConfig.default; training.family = .visualSNN; training.batchSize = 2; training.visualSNNVersion = 2; training.augmentData = false
        let config = try VisualSNNConfig.effective(training:training)
        XCTAssertThrowsError(try config.validate(graph:VisualSNNGraph.bundled()))
        XCTAssertNoThrow(try config.validate(graph:config.graph()))
    }
    func testCandidateProfilingAndDiagnosticsOnPhysicalGPU() async throws {
        try requirePhysicalGPU()
        let oldCache = Memory.cacheLimit; Memory.cacheLimit = min(oldCache,32*1024*1024)
        defer { Memory.cacheLimit = oldCache }
        var training = TrainingConfig.default;training.family = .visualSNN;training.batchSize = 8;training.augmentData = false;training.enableTemporalAugmentation = false;training.lossFunction = .contrastive;training.labelSmoothing = 0.1
        var values: [Float] = []
        for b in 0..<8 { for t in 0..<60 { for p in 0..<60 {
            values += [Float((p+b*7+t)%23)/20-0.55,Float((p*3+t+b)%19)/18-0.5,1]
        } } }
        let x = MLXArray(values,[8,60,180])
        var target = [Float](repeating:0,count:8*384);for b in 0..<8 { target[b*384+b%2] = 1 }
        let y = MLXArray(target,[8,384])
        var results: [[String:Any]] = []
        let registrations = [(VisualSNNGraph.artifactSHA256,1)] + VisualSNNGraph.centralArtifacts.keys.sorted().map { ($0,2) }
        for (hash,version) in registrations {
            for _ in 0..<90 where ProcessInfo.processInfo.thermalState.rawValue > 1 { try await Task.sleep(for:.seconds(1)) }
            let row: [String:Any] = try autoreleasepool {
                training.visualSNNVersion = version
                var config = try VisualSNNConfig.effective(training:training); config.graphArtifactSHA256 = hash
                let graph = try config.graph(),model = try VisualSNNModel(config:config,graph:graph),wrapper = SignLanguageModuleWrapper(model:model)
                let optimizer = CheckpointableAdam(learningRate:1e-4),gradient = RecurrentTrainingStep.gradient(model:wrapper,config:training)
                MLX.eval(wrapper);Memory.peakMemory = 0
                let diagnostic = model.diagnostics(x)
                if version == 2 {
                    XCTAssertGreaterThan(diagnostic.readoutSpikeRate,0)
                    XCTAssertGreaterThan(diagnostic.circuitAblation,1e-5)
                }
                let plain = model(x).asArray(Float.self)
                XCTAssertLessThan(zip(plain,diagnostic.embedding.asArray(Float.self)).map { abs($0-$1) }.max() ?? 1,1e-6)
                var times: [Double] = [],allocation: [Int] = [],norms: [String:Float] = [:]
                let thermal = ProcessInfo.processInfo.thermalState.rawValue
                for update in 0..<18 {
                    let start = Date.timeIntervalSinceReferenceDate
                    let (loss,g) = gradient(wrapper,[x,y]);MLX.eval(loss,g)
                    XCTAssertTrue(loss[0].item(Float.self).isFinite)
                    if update == 0 {
                        for (key,value) in g.flattened() {
                            XCTAssertTrue(value.asArray(Float.self).allSatisfy(\.isFinite))
                            let group = key.split(separator:".").prefix(2).joined(separator:".")
                            norms[group,default:0] += sum(square(value)).item(Float.self)
                        }
                    }
                    optimizer.update(model:wrapper,gradients:g);MLX.eval(wrapper,optimizer)
                    if update >= 2 { times.append(Date.timeIntervalSinceReferenceDate-start);allocation.append(Memory.activeMemory) }
                }
                for group in ["trainableLayers.0","trainableLayers.1","trainableLayers.3"] { XCTAssertGreaterThan(norms[group,default:0],0,"Silent gradient group \(group)") }
                let sorted = times.sorted(),peak = Memory.peakMemory
                XCTAssertLessThan(peak,512*1024*1024)
                XCTAssertLessThanOrEqual((allocation.last ?? 0)-(allocation.first ?? 0),32*1024*1024)
                return ["hash":hash,"version":version,"cells":graph.count,"median":sorted[sorted.count/2],"p95":sorted[Int(ceil(Double(sorted.count)*0.95))-1],"peakBytes":peak,"allocation":allocation,"thermalStart":thermal,"thermalEnd":ProcessInfo.processInfo.thermalState.rawValue,"threshold":config.threshold,"readoutSpikeRate":diagnostic.readoutSpikeRate,"spikeRate":diagnostic.spikeRate,"deadFraction":diagnostic.deadFraction,"clampFraction":diagnostic.clampFraction,"circuitAblation":diagnostic.circuitAblation,"staticAblation":diagnostic.staticAblation,"gradientSquaredNorms":norms]
            }
            results.append(row);print("VISUAL_CENTRAL_PROFILE " + String(data:try JSONSerialization.data(withJSONObject:row,options:.sortedKeys),encoding:.utf8)!)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("slt-central-profile.json")
        try JSONSerialization.data(withJSONObject:results,options:[.prettyPrinted,.sortedKeys]).write(to:url)
        print("Visual central profile output: \(url.path)")
    }
}

extension VisualCentralSNNTests {
    func testV2CalibrationIsVersionBounded() throws {
        var training = TrainingConfig.default;training.family = .visualSNN;training.batchSize = 2;training.augmentData = false;training.visualSNNVersion = 2
        var central = try VisualSNNConfig.effective(training:training)
        central.threshold = 0.5
        XCTAssertNoThrow(try central.validate())
        var original = VisualSNNConfig();original.threshold = 0.5
        XCTAssertThrowsError(try original.validate())
    }
}

extension VisualCentralSNNTests {
    func testV2SelectedThresholdDeliversCentralSpikesOnPhysicalGPU() throws {
        try requirePhysicalGPU()
        var training = TrainingConfig.default;training.family = .visualSNN;training.batchSize = 8;training.augmentData = false;training.visualSNNVersion = 2
        var values: [Float] = []
        for b in 0..<8 { for t in 0..<60 { for p in 0..<60 { values += [Float((p+b*7+t)%23)/20-0.55,Float((p*3+t+b)%19)/18-0.5,1] } } }
        let input = MLXArray(values,[8,60,180]),config = try VisualSNNConfig.effective(training:training)
        let model = try VisualSNNModel(config:config,graph:config.graph()),diagnostic = model.diagnostics(input)
        XCTAssertGreaterThan(diagnostic.coreOutputSpikeRate,0)
        XCTAssertGreaterThan(diagnostic.readoutSpikeRate,0)
        XCTAssertGreaterThan(diagnostic.circuitAblation,1e-5)
        XCTAssertLessThan(diagnostic.clampFraction,0.01)
        var unsupported = config;unsupported.threshold = 1
        XCTAssertThrowsError(try unsupported.validate())
    }
}

extension VisualCentralSNNTests {
    func testV2SharedTrainingContinuationRestoresFullStateOnPhysicalGPU() async throws {
        try requirePhysicalGPU()
        let stateURL = FileManager.default.documentsDirectory.appendingPathComponent("TrainingState.json"),backup = try? Data(contentsOf:FileManager.default.documentsDirectory.appendingPathComponent("TrainingState.json"))
        defer { if let backup { try? backup.write(to:stateURL,options:.atomic) } else { try? FileManager.default.removeItem(at:stateURL) } }
        let container = try ModelContainer(for:VideoSample.self,FeatureSet.self,SignLanguageTranslate.Label.self,TrainingRun.self,configurations:ModelConfiguration(isStoredInMemoryOnly:true))
        let context = container.mainContext,name = "VisualCentralFixture-"+UUID().uuidString
        let directory = FileManager.default.datasetsDirectory.appendingPathComponent("Features/"+name)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:directory) }
        var labels: [SignLanguageTranslate.Label] = []
        for index in 0..<2 {
            let label = SignLanguageTranslate.Label(name:index == 0 ? "A" : "B",type:.word)
            var embedding = [Float](repeating:0,count:384);embedding[index] = 1;label.embedding = embedding
            context.insert(label);labels.append(label)
        }
        for (index,split) in ["train","train","validation","validation","test","test"].enumerated() {
            let point = UnifiedKeypoint(id:"hand",x:Float(index%2)*0.4+0.2,y:0.4,z:nil,confidence:1)
            let frames = [FrameFeatures(timestamp:0,body:[point],leftHand:nil,rightHand:nil,sourceModel:"fixture")]
            let relative = "Features/"+name+"/\(index).json"
            try JSONEncoder().encode(frames).write(to:FileManager.default.datasetsDirectory.appendingPathComponent(relative))
            let sample = VideoSample(localPath:name+"/\(index).mov",datasetName:name);sample.split = split;sample.labels = [labels[index%2]];context.insert(sample)
            let feature = FeatureSet(modelName:"AppleVision",filePath:relative,frameCount:1);feature.videoSample = sample;context.insert(feature);sample.featureSets = [feature]
        }
        try context.save()
        var config = TrainingConfig.default;config.family = .visualSNN;config.visualSNNVersion = 2;config.batchSize = 2;config.epochs = 2;config.learningRate = 1e-4;config.augmentData = false;config.enableTemporalAugmentation = false;config.warmupEpochs = 0
        let manager = TrainingSessionManager(config:config,notificationCenter:NotificationCenter(),thermalProtection:TrainingThermalProtection(notificationCenter:NotificationCenter(),thermalState:{ .nominal }))
        manager.earlyStoppingEnabled = false
        var created: [URL] = [];defer { for url in created { try? FileManager.default.removeItem(at:url) } }
        func wait() async throws {
            for _ in 0..<1500 {
                if !manager.hasLiveWorker { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            XCTAssertFalse(manager.hasLiveWorker);XCTAssertEqual(manager.state,.completed,manager.logs.joined(separator:"\n"))
        }
        await manager.prepare();manager.startTraining(datasetPath:directory,modelContext:context,targetDatasetName:name)
        let source = try XCTUnwrap(manager.currentRunCheckpointDirectory);created.append(source)
        try await wait()
        let run = try XCTUnwrap(context.fetch(FetchDescriptor<TrainingRun>()).first),originalConfig = run.configData
        let checkpoint = try XCTUnwrap(TrainingResumeBundle.latest(in:source)),saved = try XCTUnwrap(TrainingResumeBundle.preview(at:checkpoint,in:source))
        XCTAssertEqual(saved.epoch,2);XCTAssertEqual(saved.config.visualSNNVersion,2)
        let model = try VisualSNNCheckpointStore.load(metadataURL:checkpoint)
        XCTAssertEqual(model.0.config.version,2);XCTAssertEqual(model.1.specification.family,"visual-snn-v2")
        let engine = InferenceEngine();let tester = ModelTestingViewModel(inferenceEngine:engine,modelsDirectory:source,datasetName:name)
        await tester.fetchCheckpoints();XCTAssertTrue(tester.isReady,tester.errorMessage)
        await tester.startEvaluation(modelContext:context);XCTAssertEqual(tester.testReport?.rows.count,2,tester.errorMessage)
        XCTAssertEqual(tester.testReport?.family,"visual-snn-v2")
        try await manager.resumeFromRun(run,modelContext:context,targetDatasetName:name,additionalEpochs:2)
        let child = try XCTUnwrap(manager.currentRunCheckpointDirectory);created.append(child)
        XCTAssertEqual(manager.restoredOptimizerSteps,saved.optimizer.steps);XCTAssertEqual(manager.currentLearningRate,saved.optimizer.learningRate)
        try await wait();XCTAssertEqual(manager.currentEpoch,4);XCTAssertEqual(manager.config.visualSNNVersion,2)
        let childCheckpoint = try XCTUnwrap(TrainingResumeBundle.latest(in:child)),childState = try XCTUnwrap(TrainingResumeBundle.preview(at:childCheckpoint,in:child))
        XCTAssertGreaterThan(childState.optimizer.steps,saved.optimizer.steps);XCTAssertEqual(run.configData,originalConfig)
        XCTAssertEqual(try TrainingResumeBundle.preview(at:checkpoint,in:source)?.optimizer.steps,saved.optimizer.steps)
    }
}

extension VisualCentralSNNTests {
    func testSelectedV2ControlsRemainFiniteAndBoundedOnPhysicalGPU() throws {
        try requirePhysicalGPU()
        let previousCache = Memory.cacheLimit;Memory.cacheLimit = min(previousCache,32*1024*1024);defer { Memory.cacheLimit = previousCache }
        var training = TrainingConfig.default;training.family = .visualSNN;training.visualSNNVersion = 2;training.batchSize = 8;training.augmentData = false;training.enableTemporalAugmentation = false;training.lossFunction = .contrastive
        var values: [Float] = []
        for b in 0..<8 { for t in 0..<60 { for p in 0..<60 { values += [Float((p+b*7+t)%23)/20-0.55,Float((p*3+t+b)%19)/18-0.5,1] } } }
        let x = MLXArray(values,[8,60,180]);var target = [Float](repeating:0,count:8*384);for b in 0..<8 { target[b*384+b%2] = 1 };let y = MLXArray(target,[8,384])
        for arm in SNNArm.allCases {
            try autoreleasepool {
                training.visualSNNArm = arm.rawValue
                let config = try VisualSNNConfig.effective(training:training),graph = try config.graph()
                let model = try VisualSNNModel(config:config,graph:graph),wrapper = SignLanguageModuleWrapper(model:model)
                let optimizer = CheckpointableAdam(learningRate:1e-4),gradient = RecurrentTrainingStep.gradient(model:wrapper,config:training)
                MLX.eval(wrapper);Memory.peakMemory = 0;var allocations: [Int] = []
                for _ in 0..<32 {
                    let (loss,g) = gradient(wrapper,[x,y]);XCTAssertTrue(loss[0].item(Float.self).isFinite)
                    optimizer.update(model:wrapper,gradients:g);MLX.eval(wrapper,optimizer);allocations.append(Memory.activeMemory)
                }
                let output = model(x).asArray(Float.self);XCTAssertTrue(output.allSatisfy(\.isFinite))
                for row in 0..<8 { XCTAssertEqual(output[(row*384)..<((row+1)*384)].reduce(Float(0)) { $0+$1*$1 },1,accuracy:1e-4) }
                XCTAssertLessThan(Memory.peakMemory,512*1024*1024)
                XCTAssertLessThanOrEqual((allocations.last ?? 0)-(allocations.first ?? 0),32*1024*1024)
                print("V2 CONTROL \(arm.rawValue) cells \(graph.count) parameters \(wrapper.trainableParameters().flattened().reduce(0) { $0+$1.1.size }) peak \(Memory.peakMemory) allocation \(allocations)")
            }
        }
        let free = try FileManager.default.attributesOfFileSystem(forPath:FileManager.default.documentsDirectory.path)[.systemFreeSize] as? NSNumber
        print("ATLAS_FREE_BYTES \(free?.int64Value ?? 0)")
        XCTAssertGreaterThan(free?.int64Value ?? 0,Int64(8*1024*1024*1024))
    }
}

extension VisualCentralSNNTests {
    func testV2CheckpointIncludesExactPortableGraphAndRejectsTampering() throws {
        var training = TrainingConfig.default;training.family = .visualSNN;training.visualSNNVersion = 2;training.batchSize = 2;training.augmentData = false
        let config = try VisualSNNConfig.effective(training:training)
        var spec = CheckpointModelSpecification(config:nil,classNames:["A","B"],family:"visual-snn-v2",visualSNNConfig:config)
        spec.targetContract = TrainingEvaluationPolicy.targetContract;spec.evaluationContract = TrainingEvaluationPolicy.evaluationContract
        let graphJSON = try XCTUnwrap(spec.visualSNNGraphJSON)
        let graph = try JSONDecoder().decode(VisualSNNGraph.self,from:Data(graphJSON.utf8))
        XCTAssertEqual(graph.nodes.count,1024);XCTAssertEqual(graph.outputIndices.count,50)
        XCTAssertLessThan(try JSONEncoder().encode(spec).count,1024*1024)
        XCTAssertNoThrow(try spec.validatedVisualSNNConfig())
        spec.visualSNNGraphJSON = graphJSON.replacingOccurrences(of:"visual-central-extension-v2",with:"forged-circuit")
        XCTAssertThrowsError(try spec.validatedVisualSNNConfig())
    }
}

extension VisualCentralSNNTests {
    private func requirePhysicalGPU() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical M1 is required for GPU updates, resources and continuation.")
        #endif
    }
}

extension VisualCentralSNNTests {
    func testAtlasRenderingCoexistsWithV2UpdatesAndInstalledConnectivityOnPhysicalGPU() async throws {
        try requirePhysicalGPU()
        let neighbours = try await ConnectomeAtlasStore.shared.neighbours(bodyID:"23321")
        XCTAssertEqual(neighbours.count,273)
        XCTAssertTrue(neighbours.contains { $0.id == "554467" && $0.weight == 169 && $0.direction == "out" })
        var training = TrainingConfig.default;training.family = .visualSNN;training.visualSNNVersion = 2;training.batchSize = 8;training.augmentData = false;training.lossFunction = .contrastive
        let config = try VisualSNNConfig.effective(training:training),graph = try config.graph()
        let catalogue = try await ConnectomeAtlasStore.shared.resources().0
        let geometry = try await ConnectomeAtlasStore.shared.modelGeometry(version:2)
        let colors = [SIMD4<Float>(0.3,0.3,0.3,0.25),SIMD4<Float>(0.3,0.8,0.6,1),SIMD4<Float>(0.3,0.5,0.8,1),SIMD4<Float>(0.7,0.5,0.9,1),SIMD4<Float>(1,0.6,0.2,1),SIMD4<Float>(0.3,0.8,0.6,0.3)]
        let atlas = AtlasScene.make(catalogue:catalogue,selection:AtlasModelSelection(graph:graph,arm:.connectome),geometry:geometry,detail:nil,isolate:false,brainOnly:false,overlay:true,colors:colors)
        let bytes = (atlas.points.count+atlas.lines.count)*MemoryLayout<AtlasVertex>.stride
        XCTAssertLessThan(bytes,64*1024*1024)
        let uiScene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene:uiScene);var camera = AtlasCamera();camera.focus(points:atlas.anchors.map(\.1))
        var errors: [String] = []
        let host = UIHostingController(rootView:ConnectomeAtlasRenderer(scene:atlas,camera:.constant(camera),selected:{ _ in },failure:{ errors.append($0) }))
        window.rootViewController = host;window.isHidden = false
        defer { window.isHidden = true;window.rootViewController = nil }
        try await Task.sleep(for:.milliseconds(250))
        func findMetal(_ view:UIView) -> MTKView? {
            if let metal = view as? MTKView { return metal };return view.subviews.compactMap { findMetal($0) }.first
        }
        let metal = try XCTUnwrap(findMetal(host.view));XCTAssertTrue(metal.isPaused);XCTAssertTrue(metal.enableSetNeedsDisplay)
        let oldCache = Memory.cacheLimit;Memory.cacheLimit = min(oldCache,32*1024*1024);defer { Memory.cacheLimit = oldCache }
        let model = try VisualSNNModel(config:config,graph:graph),wrapper = SignLanguageModuleWrapper(model:model),optimizer = CheckpointableAdam(learningRate:1e-4)
        let gradient = RecurrentTrainingStep.gradient(model:wrapper,config:training)
        var values: [Float] = []
        for b in 0..<8 { for t in 0..<60 { for p in 0..<60 { values += [Float((p+b*7+t)%23)/20-0.55,Float((p*3+t+b)%19)/18-0.5,1] } } }
        let x = MLXArray(values,[8,60,180]);var target = [Float](repeating:0,count:8*384);for b in 0..<8 { target[b*384+b%2] = 1 };let y = MLXArray(target,[8,384])
        MLX.eval(wrapper);Memory.peakMemory = 0
        for step in 0..<16 {
            camera.yaw = Float(step)*0.04
            host.rootView = ConnectomeAtlasRenderer(scene:atlas,camera:.constant(camera),selected:{ _ in },failure:{ errors.append($0) })
            metal.setNeedsDisplay();try await Task.sleep(for:.milliseconds(30))
            let (loss,g) = gradient(wrapper,[x,y]);XCTAssertTrue(loss[0].item(Float.self).isFinite)
            optimizer.update(model:wrapper,gradients:g);MLX.eval(wrapper,optimizer)
        }
        XCTAssertTrue(errors.isEmpty,errors.joined(separator:"; "));XCTAssertLessThan(Memory.peakMemory,512*1024*1024)
        print("ATLAS COEXISTENCE CPU vertices \(atlas.points.count+atlas.lines.count), buffer bytes \(bytes), MLX peak \(Memory.peakMemory), device current allocation \(metal.device?.currentAllocatedSize ?? 0)")
    }
}

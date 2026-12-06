import SwiftUI
import MetalKit
import simd

nonisolated struct AtlasCamera: Equatable {
    var center = SIMD3<Float>(360,310,530)
    var radius: Float = 600
    var yaw: Float = 0
    var pitch: Float = 0
    var zoom: Float = 1
    var pan = SIMD2<Float>.zero
    mutating func focus(points: [SIMD3<Float>]) {
        guard let first = points.first else { return }
        var low = first, high = first
        for point in points { low = simd_min(low,point); high = simd_max(high,point) }
        center = (low + high) * 0.5; radius = max(10,simd_length(high-low) * 0.6); zoom = 1; pan = .zero
    }
    func matrix(size: CGSize) -> simd_float4x4 {
        let aspect = max(0.1,Float(size.width / max(1,size.height)))
        var translation = matrix_identity_float4x4; translation.columns.3 = SIMD4(-center.x,-center.y,-center.z,1)
        // EM X stays horizontal; EM Z points down the CNS, EM Y is depth.
        let axes = simd_float4x4(columns:(SIMD4(1,0,0,0),SIMD4(0,0,1,0),SIMD4(0,-1,0,0),SIMD4(0,0,0,1)))
        let rotation = simd_float4x4(simd_quatf(angle:yaw,axis:SIMD3(0,1,0)) * simd_quatf(angle:pitch,axis:SIMD3(1,0,0)))
        let scale = max(0.2,min(20,zoom)) / max(10,radius)
        var projection = matrix_identity_float4x4
        projection.columns.0.x = scale / aspect; projection.columns.1.y = scale
        projection.columns.2.z = scale * 0.1; projection.columns.3 = SIMD4(pan.x,pan.y,0.5,1)
        return projection * rotation * axes * translation
    }
    func project(_ point: SIMD3<Float>, size: CGSize) -> CGPoint {
        let p = matrix(size:size) * SIMD4(point,1)
        return CGPoint(x:CGFloat(p.x+1)*size.width/2,y:CGFloat(1-p.y)*size.height/2)
    }
    func pick(at point: CGPoint, anchors: [(String,SIMD3<Float>)], size: CGSize) -> String? {
        let transform = matrix(size:size)
        var best: (String,CGFloat)?
        for (id,anchor) in anchors {
            let clip = transform * SIMD4(anchor,1)
            guard clip.z >= 0,clip.z <= 1 else { continue }
            let dx = CGFloat(clip.x+1)*size.width/2-point.x, dy = CGFloat(1-clip.y)*size.height/2-point.y
            let d = dx*dx+dy*dy
            if d <= Metrics.touchTarget * Metrics.touchTarget / 4 && (best == nil || d < best!.1) { best = (id,d) }
        }
        return best?.0
    }
}

nonisolated struct AtlasRenderState {
    private var sceneID: UUID?
    private var camera: AtlasCamera?
    mutating func update(sceneID: UUID, camera: AtlasCamera) -> Bool {
        let changed = self.sceneID != sceneID || self.camera != camera
        self.sceneID = sceneID; self.camera = camera
        return changed
    }
}

nonisolated struct AtlasVertex: Sendable {
    var position: SIMD4<Float>
    var color: SIMD4<Float>
}
nonisolated struct AtlasScene: Sendable {
    let id: UUID
    let points: [AtlasVertex]
    let lines: [AtlasVertex]
    let anchors: [(String,SIMD3<Float>)]
    let modelAnchors: [SIMD3<Float>]
    let omitted: Int
    static func make(catalogue: ConnectomeAtlasCatalogue, selection: AtlasModelSelection,
                     geometry: [String: AtlasSkeleton], detail: (String,AtlasSkeleton)?,
                     isolate: Bool, brainOnly: Bool, overlay: Bool, colors: [SIMD4<Float>], selectedID: String? = nil) -> Self {
        var points: [AtlasVertex] = [], lines: [AtlasVertex] = [], anchors: [(String,SIMD3<Float>)] = [], modelAnchors: [SIMD3<Float>] = []
        var omitted = 0, positions: [String:SIMD3<Float>] = [:]
        for cell in catalogue.cells where cell.isTracedClassified {
            let role = selection.roles[cell.id]
            guard !isolate || role != nil else { continue }
            guard let position = cell.soma ?? geometry[cell.id]?.anchor else { continue }
            guard !brainOnly || ["ol_intrinsic","cb_intrinsic","visual_projection"].contains(cell.superclass) || role != nil else { continue }
            let index = role == .input ? 2 : role == .output ? 3 : role == .support ? 1 : 0
            points.append(AtlasVertex(position:SIMD4(position,role == nil ? Metrics.atlasContextMarkerSize : Metrics.atlasModelMarkerSize),color:colors[cell.id == selectedID ? 4 : index]))
            anchors.append((cell.id,position)); positions[cell.id] = position
            if role != nil { modelAnchors.append(position) }
        }
        for (id,skeleton) in geometry.sorted(by: { $0.key < $1.key }) where selection.roles[id] != nil && id != detail?.0 {
            let role = selection.roles[id]; let color = colors[id == selectedID ? 4 : role == .input ? 2 : role == .output ? 3 : 1]
            for segment in skeleton.segments.prefix(192) {
                lines.append(AtlasVertex(position:SIMD4(segment.a,1),color:color)); lines.append(AtlasVertex(position:SIMD4(segment.b,1),color:color))
            }
            omitted += skeleton.omittedSegments
        }
        if let (id,skeleton) = detail {
            positions[id] = skeleton.anchor
            if !anchors.contains(where: { $0.0 == id }) { anchors.append((id,skeleton.anchor)) }
            for segment in skeleton.segments.prefix(12000) {
                lines.append(AtlasVertex(position:SIMD4(segment.a,1),color:colors[4])); lines.append(AtlasVertex(position:SIMD4(segment.b,1),color:colors[4]))
            }
            omitted += skeleton.omittedSegments
        }
        if overlay {
            for (a,b) in selection.edges.prefix(1000) {
                if let source = positions[a], let target = positions[b] {
                    let color = colors[5]
                    lines.append(AtlasVertex(position:SIMD4(source,1),color:color)); lines.append(AtlasVertex(position:SIMD4(target,1),color:color))
                }
            }
            omitted += max(0,selection.edges.count-1000)
        }
        // Concrete allocation ceilings, independent of file byte sizes.
        let vertexCap = 64 * 1024 * 1024 / MemoryLayout<AtlasVertex>.stride
        if lines.count + points.count > vertexCap { omitted += lines.count + points.count - vertexCap; lines = Array(lines.prefix(max(0,vertexCap-points.count))) }
        return Self(id:UUID(),points:points,lines:lines,anchors:anchors,modelAnchors:modelAnchors,omitted:omitted)
    }
}

struct ConnectomeAtlasRenderer: UIViewRepresentable {
    let scene: AtlasScene
    @Binding var camera: AtlasCamera
    let selected: (String) -> Void
    var failure: (String) -> Void = { _ in }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame:.zero,device:MTLCreateSystemDefaultDevice())
        view.isPaused = true; view.enableSetNeedsDisplay = true; view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0,0,0,0); view.isOpaque = false
        context.coordinator.attach(view)
        let orbit = UIPanGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.orbit(_:))); orbit.maximumNumberOfTouches = 1
        let pan = UIPanGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pan(_:))); pan.minimumNumberOfTouches = 2
        view.addGestureRecognizer(orbit); view.addGestureRecognizer(pan)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pinch(_:))))
        view.addGestureRecognizer(UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.tap(_:))))
        view.accessibilityLabel = "Three dimensional MaleCNS anatomy. Use the neuron list to inspect cells accessibly."
        view.accessibilityTraits = .image
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.renderState.update(sceneID:scene.id,camera:camera) {
            context.coordinator.upload(scene); view.setNeedsDisplay()
        }
    }
    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) { view.delegate = nil; coordinator.releaseBuffers() }
    @MainActor final class Coordinator: NSObject, MTKViewDelegate {
        var renderState = AtlasRenderState()
        var parent: ConnectomeAtlasRenderer
        weak var view: MTKView?
        private var pointBuffer: MTLBuffer?, lineBuffer: MTLBuffer?
        private var pointPipeline: MTLRenderPipelineState?, linePipeline: MTLRenderPipelineState?
        private var queue: MTLCommandQueue?
        private var uploaded: UUID?
        init(_ parent: ConnectomeAtlasRenderer) { self.parent = parent }
        func attach(_ view: MTKView) {
            self.view = view; view.delegate = self
            guard let device = view.device, let library = device.makeDefaultLibrary() else {
                Task { parent.failure("3D rendering is unavailable on this device. The neuron catalogue remains accessible.") }; return
            }
            queue = device.makeCommandQueue()
            guard queue != nil else { Task { parent.failure("A GPU rendering queue is unavailable. Use the neuron catalogue.") }; return }
            for isPoint in [true,false] {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name:"atlas_vertex")
                descriptor.fragmentFunction = library.makeFunction(name:isPoint ? "atlas_point" : "atlas_line")
                descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
                descriptor.colorAttachments[0].isBlendingEnabled = true
                descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
                descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                do {
                    let pipeline = try device.makeRenderPipelineState(descriptor:descriptor)
                    if isPoint { pointPipeline = pipeline } else { linePipeline = pipeline }
                } catch {
                    Task { parent.failure("3D shader setup failed. The neuron catalogue remains accessible.") }
                }
            }
        }
        func upload(_ scene: AtlasScene) {
            guard uploaded != scene.id, let device = view?.device else { return }
            pointBuffer = scene.points.withUnsafeBytes { $0.isEmpty ? nil : device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared) }
            lineBuffer = scene.lines.withUnsafeBytes { $0.isEmpty ? nil : device.makeBuffer(bytes:$0.baseAddress!,length:$0.count,options:.storageModeShared) }
            if (!scene.points.isEmpty && pointBuffer == nil) || (!scene.lines.isEmpty && lineBuffer == nil) {
                Task { parent.failure("GPU buffers could not be allocated. Use the neuron catalogue.") }
            }
            uploaded = scene.id
        }
        func releaseBuffers() { pointBuffer = nil; lineBuffer = nil; queue = nil }
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.setNeedsDisplay() }
        func draw(in view: MTKView) {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let command = queue?.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor:pass) else { return }
            var matrix = parent.camera.matrix(size:view.bounds.size)
            encoder.setVertexBytes(&matrix,length:MemoryLayout<simd_float4x4>.stride,index:1)
            if let linePipeline, let lineBuffer {
                encoder.setRenderPipelineState(linePipeline); encoder.setVertexBuffer(lineBuffer,offset:0,index:0)
                encoder.drawPrimitives(type:.line,vertexStart:0,vertexCount:parent.scene.lines.count)
            }
            if let pointPipeline, let pointBuffer {
                encoder.setRenderPipelineState(pointPipeline); encoder.setVertexBuffer(pointBuffer,offset:0,index:0)
                encoder.drawPrimitives(type:.point,vertexStart:0,vertexCount:parent.scene.points.count)
            }
            encoder.endEncoding(); command.present(drawable); command.commit()
        }
        @objc func orbit(_ gesture: UIPanGestureRecognizer) {
            guard let view else { return }; let p = gesture.translation(in:view); gesture.setTranslation(.zero,in:view)
            parent.camera.yaw += Float(p.x) * 0.008; parent.camera.pitch = min(1.5,max(-1.5,parent.camera.pitch+Float(p.y)*0.008))
            view.setNeedsDisplay()
        }
        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view else { return }; let p = gesture.translation(in:view); gesture.setTranslation(.zero,in:view)
            parent.camera.pan += SIMD2(Float(p.x/max(1,view.bounds.width))*2,-Float(p.y/max(1,view.bounds.height))*2); view.setNeedsDisplay()
        }
        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            parent.camera.zoom = max(0.2,min(20,parent.camera.zoom*Float(gesture.scale))); gesture.scale = 1; view?.setNeedsDisplay()
        }
        @objc func tap(_ gesture: UITapGestureRecognizer) {
            guard let view, let id = parent.camera.pick(at:gesture.location(in:view),anchors:parent.scene.anchors,size:view.bounds.size) else { return }
            parent.selected(id)
        }
    }
}

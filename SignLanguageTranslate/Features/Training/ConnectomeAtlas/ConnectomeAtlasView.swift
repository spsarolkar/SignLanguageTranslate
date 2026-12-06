import SwiftUI
import UniformTypeIdentifiers

struct ConnectomeAtlasView: View {
    let selection: AtlasModelSelection
    let workerActive: Bool
    var expanded = false
    @State private var catalogue: ConnectomeAtlasCatalogue?
    @State private var geometry: [String:AtlasSkeleton] = [:]
    @State private var cacheStatus: AtlasCacheStatistics?
    @State private var scene: AtlasScene?
    @State private var camera = AtlasCamera()
    @State private var selectedID: String?
    @State private var sceneTicket = UUID()
    @State private var requests = AtlasRequestLifetime()
    @State private var detail: (String,AtlasSkeleton)?
    @State private var neighbours: [AtlasNeighbour] = []
    @State private var detailState = "Select a neuron in 3D or search the catalogue."
    @State private var neighbourState = ""
    @State private var neighbourLimit = 100
    @State private var error: String?
    @State private var query = ""
    @State private var allAnnotations = false
    @State private var modelOnly = false
    @State private var brainOnly = false
    @State private var overlay = false
    @State private var filtered: [AtlasCell] = []
    @State private var visibleLimit = 100
    @State private var fullscreen = false
    @State private var importer = false
    @State private var importURL: URL?
    @State private var importBytes: Int64 = 0
    @State private var confirmImport = false
    @State private var importing = false
    @State private var showsCatalogue = false
    private var selectedCell: AtlasCell? { selectedID.flatMap { catalogue?.cell($0) } }

    var body: some View {
        VStack(alignment:.leading,spacing:Spacing.md) {
            header
            if let scene {
                ConnectomeAtlasRenderer(scene:scene,camera:$camera,selected:{ selectedID = $0 },failure:{ error = $0 })
                    .frame(height:expanded ? Metrics.atlasFullHeight : Metrics.atlasHeight)
                    .background(Palette.well,in:RoundedRectangle(cornerRadius:Radius.card))
                    .clipShape(RoundedRectangle(cornerRadius:Radius.card))
                cameraControls
                legend
                Text("\(scene.points.count) displayed cell markers · \(scene.lines.count / 2) line segments · \(scene.omitted) segments/edges omitted at this detail level")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
                Text("Measured soma positions and simplified published skeletons, in MaleCNS EM space (µm). Missing soma uses a labelled skeleton display anchor. The cloud is anatomical context, not a whole-CNS simulation. Orbit: drag · pan: two fingers · zoom: pinch.")
                    .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                if let cacheStatus {
                    Text("Downloaded detail cache: \(cacheStatus.skeletonCount) skeletons · \(ByteCountFormatter.string(fromByteCount:Int64(cacheStatus.bytes),countStyle:.file)). Bundled model geometry and connectivity packs are separate.")
                        .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
                }
                inspector
                catalogueSection
            } else if let error { Text(error).font(Typo.body).foregroundStyle(Palette.warning) }
            else { ProgressView("Loading anatomical catalogue…") }
            if let error,scene != nil { Text(error).font(Typo.caption).foregroundStyle(Palette.warning) }
        }
        .font(Typo.body).foregroundStyle(Palette.textPrimary)
        .task(id:selection.identity) { await load() }
        .task(id:"\(query)|\(allAnnotations)|\(selection.identity)") { await filterCatalogue() }
        .task(id:"\(selection.identity)|\(modelOnly)|\(brainOnly)|\(overlay)|\(detail?.0 ?? "")") { await rebuild() }
        .task(id:selectedID) { await inspectSelection() }
        .onChange(of:selectedID) { _,_ in requests.cancelDetail() }
        .onChange(of:workerActive) { _,active in if active { requests.cancelAll() } }
        .onDisappear { requests.cancelAll(); if let importURL { importURL.stopAccessingSecurityScopedResource() } }
        .sheet(isPresented:$fullscreen) {
            NavigationStack {
                ScrollView { ConnectomeAtlasView(selection:selection,workerActive:workerActive,expanded:true).padding(Spacing.lg) }
                    .background(Palette.ground).navigationTitle("MaleCNS neuron explorer")
                    .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done") { fullscreen = false }.frame(minHeight:Metrics.touchTarget) } }
            }.preferredColorScheme(.dark)
        }
        .fileImporter(isPresented:$importer,allowedContentTypes:[.folder]) { result in
            do {
                let url = try result.get(); _ = url.startAccessingSecurityScopedResource(); importURL = url
                Task {
                    do { importBytes = try await ConnectomeAtlasStore.shared.packByteCount(at:url); confirmImport = true }
                    catch { self.error = error.localizedDescription; url.stopAccessingSecurityScopedResource(); importURL = nil }
                }
            } catch { self.error = error.localizedDescription }
        }
        .alert("Import atlas connectivity pack?",isPresented:$confirmImport) {
            Button("Import") { startImport() }
            Button("Cancel",role:.cancel) { importURL?.stopAccessingSecurityScopedResource(); importURL = nil }
        } message: { Text("Measured pack size: \(ByteCountFormatter.string(fromByteCount:importBytes,countStyle:.file)). Free storage is checked before copying. This replaces only the atlas connectivity pack.") }
    }
    private var header: some View {
        HStack {
            VStack(alignment:.leading,spacing:Spacing.xxs) {
                Text("MaleCNS · 3D neuron explorer").font(Typo.headline)
                Text("\(catalogue?.cells.count ?? 0) published annotated bodies · \(selection.roles.count) model cells · \(selection.roles.values.filter { $0 == .input }.count) inputs · \(selection.roles.values.filter { $0 == .output }.count) readouts")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            }
            Spacer()
            if !expanded {
                Button { fullscreen = true } label: { Image(systemName:"arrow.up.left.and.arrow.down.right").frame(width:Metrics.touchTarget,height:Metrics.touchTarget) }
                    .accessibilityLabel("Expand neuron explorer")
            }
        }
    }
    private var cameraControls: some View {
        VStack(alignment:.leading,spacing:Spacing.sm) {
            ViewThatFits(in:.horizontal) {
                HStack { focusButtons }
                VStack(alignment:.leading) { focusButtons }
            }
            Toggle("Isolate experiment",isOn:$modelOnly).frame(minHeight:Metrics.touchTarget)
            Toggle("Brain cell classes",isOn:$brainOnly).frame(minHeight:Metrics.touchTarget)
            Text("Brain-class filter includes annotated ol_intrinsic, visual_projection and cb_intrinsic cells; it is not an ROI mesh boundary.")
                .font(Typo.caption2).foregroundStyle(Palette.textTertiary)
            if selection.arm != .conventional { Toggle("Logical model connections (up to 1,000)",isOn:$overlay).frame(minHeight:Metrics.touchTarget) }
            Text(selection.arm == .connectome ? "Connection lines show directed graph partners via display anchors, not anatomical synapse sites. Inspect In/Out to identify direction." : "Anatomy is unchanged. This control's wiring is synthetic; any model connection overlay is not biological axon geometry.")
                .font(Typo.caption).foregroundStyle(Palette.textTertiary)
        }.tint(Palette.accent)
    }
    @ViewBuilder private var focusButtons: some View {
        Button("Full CNS / reset") { camera = AtlasCamera(); if let scene { camera.focus(points:scene.anchors.map(\.1)) } }
            .frame(minHeight:Metrics.touchTarget)
        Button("Focus experiment") { if let scene { camera.focus(points:scene.modelAnchors) } }.frame(minHeight:Metrics.touchTarget)
        Button("Zoom in") { camera.zoom = min(20,camera.zoom * 1.5) }.frame(minHeight:Metrics.touchTarget)
        Button("Zoom out") { camera.zoom = max(0.2,camera.zoom / 1.5) }.frame(minHeight:Metrics.touchTarget)
    }
    private var legend: some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:Spacing.md) { roleLegend }
            VStack(alignment:.leading,spacing:Spacing.sm) { roleLegend }
        }.font(Typo.caption)
    }
    @ViewBuilder private var roleLegend: some View {
        Text("● Context").foregroundStyle(Palette.textTertiary)
        Text("● Circuit").foregroundStyle(Palette.accent)
        Text("● Artificial input").foregroundStyle(Palette.accentBlue)
        Text("● Embedding readout").foregroundStyle(Palette.accentViolet)
        Text("● Selected").foregroundStyle(Palette.warning)
    }
    private var inspector: some View {
        VStack(alignment:.leading,spacing:Spacing.sm) {
            if let id = selectedID {
                Text("\(selectedCell?.type.isEmpty == false ? selectedCell!.type : "Unclassified segment") · \(id)").font(Typo.monoMetric)
                Text(selection.roles[id]?.rawValue ?? "Outside this experiment").font(Typo.headline).foregroundStyle(Palette.accent)
                if let cell = selectedCell {
                    Text("\(cell.status) · \(cell.superclass) · \(cell.cellClass) · side \(cell.side)").font(Typo.caption)
                    if let soma = cell.soma { Text("Measured soma µm: \(soma.x), \(soma.y), \(soma.z)").font(Typo.monoCaption) }
                    else { Text("No annotated soma. Skeleton anchor is for display only.").font(Typo.caption).foregroundStyle(Palette.warning) }
                }
                if let sampling = selection.inputSampling[id] {
                    Text("Encoder column q/r: \(sampling.column.x), \(sampling.column.y) · pose-space x/y: \(sampling.coordinate.x), \(sampling.coordinate.y)")
                        .font(Typo.monoCaption)
                    Text("These are artificial heatmap sampling coordinates, not anatomical XYZ.").font(Typo.caption2).foregroundStyle(Palette.textTertiary)
                }
                if let provenance = detail?.0 == id ? detail?.1 : geometry[id],let hash = provenance.sourceSHA256 {
                    Text("Morphology SHA256: \(hash)").font(Typo.monoCaption).textSelection(.enabled)
                    if let generation = provenance.sourceGeneration { Text("Object generation: \(generation)").font(Typo.monoCaption) }
                    if let source = provenance.sourceURL,let url = URL(string:source) { Link("Published morphology source",destination:url).frame(minHeight:Metrics.touchTarget) }
                }
                if selection.roles[id] == .input {
                    Text("Artificial drive: body, left-hand and right-hand heatmaps, plus their positive/negative temporal changes (9 channels) → shared learned adapter → point-neuron LIF. No one-joint/one-cell mapping or anatomical dendritic injection site is claimed.")
                } else if selection.roles[id] == .output {
                    Text("Task readout: mean/final spike and membrane activity → learned embedding head, alongside the static pose branch → normalized 384-value output. This head is artificial, not a natural fly motor output.")
                }
                Text(detailState).font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
                HStack {
                    Button("Load / retry detail") { requests.replaceDetail { await loadDetail(id:id,network:!workerActive) } }.frame(minHeight:Metrics.touchTarget)
                    Button("Focus cell") { if let point = detail?.1.anchor ?? selectedCell?.soma ?? geometry[id]?.anchor { camera.focus(points:[point]); camera.radius = 50 } }.frame(minHeight:Metrics.touchTarget)
                }
                Text(neighbourState).font(Typo.caption).foregroundStyle(Palette.textTertiary)
                if !neighbours.isEmpty {
                    ScrollView { LazyVStack(alignment:.leading) {
                        ForEach(Array(neighbours.prefix(neighbourLimit).enumerated()),id:\.offset) { _,row in
                            Button { selectedID = row.id } label: { Text("\(row.direction == "in" ? "In ←" : "Out →") \(row.id) · weight \(row.weight)").font(Typo.monoCaption).frame(minHeight:Metrics.touchTarget) }
                        }
                    }}.frame(maxHeight:Metrics.atlasInspectorHeight)
                    if neighbours.count > neighbourLimit { Button("Show next 100 partners") { neighbourLimit += 100 }.frame(minHeight:Metrics.touchTarget) }
                    Text("Incoming/outgoing weights are source synapse counts, not trained strengths.").font(Typo.caption2)
                }
            } else { Text(detailState).foregroundStyle(Palette.textSecondary) }
            if workerActive { Text("Training is active: network detail loading and pack imports are deferred. Bundled geometry remains available.").font(Typo.caption).foregroundStyle(Palette.warning) }
            Button(importing ? "Cancel pack import" : "Import connectivity pack from Files") {
                if importing { requests.cancelImport() } else { importer = true }
            }.disabled(workerActive).frame(minHeight:Metrics.touchTarget)
        }.padding(Spacing.md).background(Palette.surfaceRaised,in:RoundedRectangle(cornerRadius:Radius.card))
    }
    private var catalogueSection: some View {
        DisclosureGroup(isExpanded:$showsCatalogue) {
            VStack(alignment:.leading,spacing:Spacing.sm) {
                TextField("Body ID or cell type",text:$query).textFieldStyle(.roundedBorder).frame(minHeight:Metrics.touchTarget)
                Toggle("Include other annotation statuses",isOn:$allAnnotations).frame(minHeight:Metrics.touchTarget)
                Text("\(filtered.count) matching bodies · \(selection.roles.count) cells in selected model").font(Typo.monoCaption)
                ScrollView { LazyVStack(alignment:.leading,spacing:Spacing.xxs) {
                    ForEach(filtered.prefix(visibleLimit)) { cell in
                        Button { selectedID = cell.id } label: {
                            HStack { Text(cell.type.isEmpty ? "Unclassified" : cell.type); Spacer(); Text(cell.id).font(Typo.monoCaption); if let role = selection.roles[cell.id] { Text(role.rawValue).font(Typo.caption2) } }
                                .frame(minHeight:Metrics.touchTarget).contentShape(Rectangle())
                        }.accessibilityLabel("\(cell.type), body \(cell.id), \(selection.roles[cell.id]?.rawValue ?? "outside model"), \(cell.soma == nil ? "no annotated soma" : "measured soma")")
                    }
                    if filtered.count > visibleLimit { Button("Show next 100") { visibleLimit += 100 }.frame(minHeight:Metrics.touchTarget) }
                }}.frame(height:Metrics.atlasInspectorHeight)
                if let catalogue { Text(catalogue.attribution).font(Typo.caption2).foregroundStyle(Palette.textTertiary) }
                Link("Official source and coordinate methods",destination:URL(string:"https://male-cns.janelia.org/download/")!).frame(minHeight:Metrics.touchTarget)
            }
        } label: { Text("Search / accessible neuron list").frame(minHeight:Metrics.touchTarget) }.tint(Palette.accent)
    }
    private func load() async {
        guard !Task.isCancelled else { return }
        scene = nil; error = nil; detail = nil
        do {
            let result = try await ConnectomeAtlasStore.shared.resources()
            try Task.checkCancellation()
            let loadedGeometry: [String:AtlasSkeleton]
            if selection.graphVersion == 2 {
                loadedGeometry = try await ConnectomeAtlasStore.shared.modelGeometry(version:2)
            } else { loadedGeometry = result.1 }
            let status = try? await ConnectomeAtlasStore.shared.cacheStatistics()
            try Task.checkCancellation(); catalogue = result.0; geometry = loadedGeometry; cacheStatus = status
            await filterCatalogue(); await rebuild()
            if let scene { camera.focus(points:scene.anchors.map(\.1)) }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func filterCatalogue() async {
        guard !Task.isCancelled,let catalogue else { return }
        let search = query.trimmingCharacters(in:.whitespacesAndNewlines).lowercased(), all = allAnnotations
        let result = await Task.detached(priority:.utility) {
            catalogue.cells.filter { (all || $0.isTracedClassified) && (search.isEmpty || $0.id.contains(search) || $0.type.lowercased().contains(search)) }
        }.value
        guard !Task.isCancelled else { return }; filtered = result; visibleLimit = 100
    }
    private func rebuild() async {
        guard !Task.isCancelled,let catalogue else { return }
        let ticket = UUID(); sceneTicket = ticket
        let selected = selectedID
        let geometry = geometry, detail = detail, modelOnly = modelOnly, brainOnly = brainOnly, overlay = overlay, selection = selection
        func rgba(_ color: Color,alpha:Float = 1) -> SIMD4<Float> {
            var r:CGFloat = 0,g:CGFloat = 0,b:CGFloat = 0,a:CGFloat = 0; UIColor(color).getRed(&r,green:&g,blue:&b,alpha:&a)
            return SIMD4(Float(r),Float(g),Float(b),alpha)
        }
        let colors = [rgba(Palette.textQuaternary,alpha:Float(Opacity.inFlight)),rgba(Palette.accent),rgba(Palette.accentBlue),rgba(Palette.accentViolet),rgba(Palette.warning),rgba(Palette.accent,alpha:Float(Opacity.inFlight))]
        let result = await Task.detached(priority:.utility) { AtlasScene.make(catalogue:catalogue,selection:selection,geometry:geometry,detail:detail,isolate:modelOnly,brainOnly:brainOnly,overlay:overlay,colors:colors,selectedID:selected) }.value
        guard !Task.isCancelled,sceneTicket == ticket else { return }; scene = result
    }
    private func inspectSelection() async {
        guard let id = selectedID else { return }
        detail = nil; neighbours = []; neighbourLimit = 100; detailState = geometry[id] == nil ? "Detail not loaded. Tap Load to fetch published morphology." : "Bundled simplified morphology. Tap Load for greater detail."
        do {
            let rows = try await ConnectomeAtlasStore.shared.neighbours(bodyID:id)
            guard selectedID == id,!Task.isCancelled else { return }; neighbours = rows; neighbourState = "\(rows.count) anatomical partner rows."
        } catch { if selectedID == id { neighbourState = error.localizedDescription } }
        await rebuild()
    }
    private func loadDetail(id:String,network:Bool) async {
        detailState = network ? "Loading published SWC…" : "Reading cached detail only…"
        do {
            let value = try await ConnectomeAtlasStore.shared.skeleton(bodyID:id,allowNetwork:network)
            guard selectedID == id,!Task.isCancelled else { return }
            cacheStatus = try? await ConnectomeAtlasStore.shared.cacheStatistics()
            guard selectedID == id,!Task.isCancelled else { return }
            detail = (id,value); detailState = "\(value.sourceVertices) source vertices · \(value.segments.count) displayed segments · \(value.omittedSegments) omitted. Source: official non-mirrored SWC, 8 nm → µm."
            await rebuild()
        } catch { if selectedID == id { detailState = error.localizedDescription } }
    }
    private func startImport() {
        guard let url = importURL,!workerActive else { return }; importing = true
        requests.replaceImport {
            defer { importing = false; url.stopAccessingSecurityScopedResource(); importURL = nil }
            do { try await ConnectomeAtlasStore.shared.importPack(from:url); error = nil; await inspectSelection() }
            catch { self.error = error.localizedDescription }
        }
    }
}

/// Owns cancellable viewer work independently of the training worker.
@MainActor final class AtlasRequestLifetime {
    // Match the lifecycle owners: avoid the toolchain's isolated-deinit runtime fault.
    nonisolated deinit {}
    private var detail: Task<Void,Never>?
    private var importing: Task<Void,Never>?
    func replaceDetail(_ operation: @escaping @MainActor () async -> Void) {
        detail?.cancel();detail = Task { await operation() }
    }
    func replaceImport(_ operation: @escaping @MainActor () async -> Void) {
        importing?.cancel();importing = Task { await operation() }
    }
    func cancelDetail() { detail?.cancel(); detail = nil }
    func cancelImport() { importing?.cancel(); importing = nil }
    func cancelAll() { cancelDetail(); cancelImport() }
}

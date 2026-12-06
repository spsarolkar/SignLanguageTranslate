import SwiftUI

/// A lossless aggregation by cell type, not invented neuron positions or live activity.
nonisolated struct VisualSNNDiagram {
    enum Role: Int, CaseIterable { case input, support, output }
    struct Population: Identifiable {
        let id: String
        let count: Int
        let role: Role
    }
    struct Connection {
        let source: String
        let target: String
        let pairs: Int
        let sourceSynapses: Int?
    }
    let graphVersion: Int
    let arm: SNNArm
    let populations: [Population]
    let connections: [Connection]
    let cellCount: Int
    let pairCount: Int
    let inputCount: Int
    let outputCount: Int
    let parameterCount: Int

    init(graph: VisualSNNGraph, arm: SNNArm) {
        self.graphVersion = graph.version
        self.arm = arm
        let inputs = Set(graph.inputIndices), outputs = Set(graph.outputIndices)
        let grouped = Dictionary(grouping: graph.nodes.indices, by: { graph.nodes[$0].type })
        var cells: [Population] = []
        for (type, indices) in grouped {
            let role: Role
            if indices.allSatisfy({ inputs.contains($0) }) { role = .input }
            else if indices.allSatisfy({ outputs.contains($0) }) { role = .output }
            else { role = .support }
            cells.append(Population(id: type, count: indices.count, role: role))
        }
        cells.sort {
            if $0.role.rawValue == $1.role.rawValue { return $0.id < $1.id }
            return $0.role.rawValue < $1.role.rawValue
        }
        populations = cells
        if arm == .conventional {
            connections = cells.flatMap { source in cells.map { target in
                Connection(source: source.id, target: target.id, pairs: source.count * target.count, sourceSynapses: nil)
            }}
            pairCount = graph.count * graph.count
        } else {
            struct Pair: Hashable { let source: String; let target: String }
            var aggregate: [Pair: (pairs: Int, synapses: Int)] = [:]
            for edge in graph.edges(arm) {
                let pair = Pair(source: graph.nodes[edge[0]].type, target: graph.nodes[edge[1]].type)
                let previous = aggregate[pair, default: (0, 0)]
                aggregate[pair] = (previous.pairs + 1, previous.synapses + edge[2])
            }
            connections = aggregate.map { Connection(source: $0.key.source, target: $0.key.target,
                pairs: $0.value.pairs, sourceSynapses: $0.value.synapses) }
                .sorted { $0.source == $1.source ? $0.target < $1.target : $0.source < $1.source }
            pairCount = graph.edges(arm).count
        }
        cellCount = graph.count; inputCount = graph.inputIndices.count; outputCount = graph.outputIndices.count
        parameterCount = 10 + pairCount + 360 * 32 + 32 + (outputCount * 2 + 32) * 384 + 384
    }

    var title: String {
        switch arm {
        case .connectome: return graphVersion == 1 ? "MaleCNS visual motion patch" : "MaleCNS visual-to-central extension"
        case .shuffled: return "Shuffled visual patch control"
        case .conventional: return "Conventional dense LIF control"
        }
    }
    var topologyExplanation: String {
        switch arm {
        case .connectome: return "Fly-derived connection pattern stays fixed; strengths on the existing connections learn."
        case .shuffled: return "Rewired control: same cells, input/output mapping and directed degrees; spatial and cell-type wiring is shuffled. The rewired pattern stays fixed during training."
        case .conventional: return "Dense control: every recurrent matrix position learns, including self-connections. It uses the same cells and readout, but does not use fly wiring."
        }
    }
    func population(_ id: String) -> Population? { populations.first { $0.id == id } }
    func incoming(_ id: String) -> Int { connections.filter { $0.target == id }.reduce(0) { $0 + $1.pairs } }
    func outgoing(_ id: String) -> Int { connections.filter { $0.source == id }.reduce(0) { $0 + $1.pairs } }

    /// A type-layout coordinate in [0,1], deliberately unrelated to anatomical XYZ.
    func position(_ population: Population) -> CGPoint {
        let column = populations.filter { $0.role == population.role }
        let row = column.firstIndex { $0.id == population.id } ?? 0
        return CGPoint(x: (Double(population.role.rawValue) + 0.5) / 3,
            y: (Double(row) + 0.5) / Double(column.count))
    }

    /// History must use the checkpoint's actual arm, even if run config disagrees.
    static func recorded(graph: VisualSNNGraph, specification: CheckpointModelSpecification) throws -> Self {
        let config = try specification.validatedVisualSNNConfig()
        try config.validate(graph: graph)
        return Self(graph: graph, arm: config.arm)
    }
}

struct VisualSNNArchitectureView: View {
    let arm: String
    @ObservedObject private var manager: TrainingSessionManager
    var savedRun: TrainingRun?
    var training: TrainingConfig?
    @State private var graph: VisualSNNGraph?
    @State private var diagram: VisualSNNDiagram?
    @State private var error: String?
    @State private var showsTypeReference = false
    @State private var selectedType: String? = "T4a"

    init(arm: String, savedRun: TrainingRun? = nil, training: TrainingConfig? = nil, previewGraph: VisualSNNGraph? = nil, manager: TrainingSessionManager? = nil) {
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
        self.arm = arm; self.savedRun = savedRun; self.training = training
        _graph = State(initialValue: previewGraph)
        _diagram = State(initialValue: previewGraph.flatMap { graph in
            SNNArm(rawValue: arm).map { VisualSNNDiagram(graph: graph, arm: $0) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            Text("Visual SNN · experimental").font(Typo.title2)
            if let error {
                Text(error).font(Typo.body).foregroundStyle(Palette.danger)
            } else if let graph, let diagram {
                Text(diagram.title).font(Typo.headline).foregroundStyle(Palette.accent)
                    .fixedSize(horizontal: false, vertical: true)
                if savedRun != nil {
                    Text("Checkpoint topology · recorded training settings")
                        .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ConnectomeAtlasView(selection: AtlasModelSelection(graph: graph, arm: diagram.arm), workerActive: manager.hasLiveWorker)
                DisclosureGroup(isExpanded: $showsTypeReference) {
                    if diagram.graphVersion == 1 { locationSection(diagram) }
                    networkSection(diagram)
                } label: { Text("Type aggregation and schematic reference").frame(minHeight:Metrics.touchTarget) }.font(Typo.body).tint(Palette.accent)
                computationSection(diagram)
                trainingSection(diagram)
                provenanceSection(graph)
            } else { ProgressView("Reading visual patch…") }
        }
        .padding(Spacing.lg).foregroundStyle(Palette.textPrimary)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: Radius.panel))
        .task(id: "\(savedRun?.id.uuidString ?? "preview")-\(arm)-\(training?.visualSNNVersion ?? 1)") { load() }
    }

    private var recordedTraining: TrainingConfig? { savedRun?.config ?? training }

    private func load() {
        error = nil
        do {
            let loaded: VisualSNNGraph
            let result: VisualSNNDiagram
            if let savedRun {
                let directory = TrainingSessionManager.shared.getRunCheckpointDirectory(runName: savedRun.name)
                let metadata = try VisualSNNCheckpointStore.readMetadata(at: directory.appendingPathComponent("best_metadata.json"))
                loaded = try metadata.specification.validatedVisualSNNConfig().graph()
                result = try .recorded(graph: loaded, specification: metadata.specification)
            } else {
                guard let selected = SNNArm(rawValue: arm) else {
                    throw TrainingEvaluationError.invalid("Unknown Visual SNN topology; no network preview is available.")
                }
                if let training { loaded = try VisualSNNConfig.effective(training: training).graph() }
                else { loaded = try VisualSNNGraph.bundled() }
                result = .init(graph: loaded, arm: selected)
            }
            graph = loaded; diagram = result
        } catch {
            graph = nil; diagram = nil; self.error = error.localizedDescription
        }
    }

    private func locationSection(_ diagram: VisualSNNDiagram) -> some View {
        section("Where our circuit comes from") {
            FlyCNSLocationView()
            Text("Schematic location, not an anatomical reconstruction or a whole-brain network plot. Highlight: a bounded right visual-motion motif; the rest of the CNS is outside this model. CT1 support includes a contralateral cell body.")
                .font(Typo.caption).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Text(diagram.topologyExplanation).font(Typo.body).fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.architectureTileMinWidth))], alignment: .leading, spacing: Spacing.md) {
                metric("Cells in model", diagram.cellCount)
                metric(diagram.arm == .conventional ? "Recurrent positions" : "Directed cell pairs", diagram.pairCount)
                metric("Lamina input cells", diagram.inputCount)
                metric(diagram.graphVersion == 1 ? "T4/T5 readout cells" : "Central readout cells", diagram.outputCount)
            }
        }
    }

    private func networkSection(_ diagram: VisualSNNDiagram) -> some View {
        section("Explore the selected network") {
            Text("Tap a cell type to highlight its incoming and outgoing connections. Each tile groups real cells of that type; curves aggregate the selected topology's directed cell pairs.")
                .font(Typo.body).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                columnTitle("Lamina input")
                columnTitle("Supporting cells")
                columnTitle("T4/T5 readout")
            }
            VisualSNNNetworkPlot(diagram: diagram, selectedType: $selectedType)
            HStack(spacing: Spacing.lg) {
                legend("Incoming", Palette.accentBlue)
                legend("Outgoing", Palette.accent)
            }.font(Typo.caption)
            if let selectedType, let population = diagram.population(selectedType) {
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    Text("\(population.id) · \(population.count) cells").font(Typo.monoMetric)
                    Text(population.role == .input ? "Input adapter drives this population." :
                        (population.role == .output ? "This population contributes spike and membrane activity to the embedding readout." :
                         "Recurrent supporting population inside the selected motif."))
                        .font(Typo.body).fixedSize(horizontal: false, vertical: true)
                    Text("Incoming: \(diagram.incoming(selectedType)) · outgoing: \(diagram.outgoing(selectedType)) directed cell pairs")
                        .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
                }.padding(Spacing.md).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card))
            }
            Text("Layout is grouped by cell type, not physical neuron positions. Curves show connectivity, not live spikes or learned weight magnitude. Blue enters the selected type; teal leaves it; violet marks within-type recurrence.")
                .font(Typo.caption).foregroundStyle(Palette.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func computationSection(_ diagram: VisualSNNDiagram) -> some View {
        section("From keypoints to a sign embedding") {
            stage("1 · Keypoint time series", "[B, 60, 180] · neck-centred x/y/confidence", "18 body + 21 left-hand + 21 right-hand landmarks; confidence is not depth.")
            flowArrow()
            stage("2 · Spatial and motion encoder", "3 heatmaps + positive/negative changes = 9 channels", "Confidence masks missing points. A learned input adapter drives only the \(diagram.inputCount) lamina input cells. These are keypoint heatmaps, not raw retinal images.")
            flowArrow()
            stage("3 · Recurrent spiking circuit", "60 sequential LIF steps · \(diagram.cellCount) cells", "Each frame updates membrane voltage, produces hard threshold spikes and resets spiking cells. State starts fresh for each clip.")
            flowArrow()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.navigationColumnMinWidth))], alignment: .leading, spacing: Spacing.md) { readoutBranches(diagram) }
            flowArrow()
            stage("5 · Combine and project", "\(diagram.outputCount * 2) circuit values + 32 pose values → 384 values", "Concatenation → learned projection → L2 normalization. The static branch can contribute to recognition; the controls test whether the fly wiring adds value.")
        }
    }

    @ViewBuilder private func readoutBranches(_ diagram: VisualSNNDiagram) -> some View {
        stage("4a · Circuit readout", "\(diagram.outputCount) \(diagram.graphVersion == 1 ? "T4/T5" : "central") cells → \(diagram.outputCount * 2) values", "Mean + final spikes and membrane voltage. This is our task readout, not a fly motor output.")
            .frame(minWidth: Metrics.navigationColumnMinWidth)
        stage("4b · Static pose branch", "Mean + final pose: 360 → 32 values", "A parallel learned branch retains handshape and body-relative position.")
            .frame(minWidth: Metrics.navigationColumnMinWidth)
    }

    private func trainingSection(_ diagram: VisualSNNDiagram) -> some View {
        section("How this network learns") {
            Text("Real on-device training of software-simulated spiking neurons.")
                .font(Typo.headline).foregroundStyle(Palette.accentBlue).fixedSize(horizontal: false, vertical: true)
            stage("Forward pass", "Hard spikes · leak 0.8 · threshold \(diagram.graphVersion == 1 ? 1.0 : 0.5) · recurrent gain 0.7", "Dense Metal operations simulate the circuit for the clip. This is not event-driven neuromorphic execution or a physiological fly-brain simulation.")
            flowArrow()
            stage("Embedding objective", objectiveTitle, "Compare the video embedding with stored word-target embeddings. Word top-1/top-5 accuracy is evaluated separately; cosine similarity is not word accuracy.")
            flowArrow()
            stage("Backward pass → Adam update", optimizerTitle, "Backpropagate through the 60 time steps. A smooth sigmoid surrogate supplies gradients at the hard spike threshold; the forward pass still uses discrete spikes.")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.navigationColumnMinWidth))], alignment: .leading, spacing: Spacing.md) {
                stage("Learns", "\(diagram.parameterCount) trainable values", diagram.arm == .conventional ?
                    "Input adapter, full recurrent matrix, static pose branch and embedding head." :
                    "Input adapter, strengths on existing edges, static pose branch and embedding head. Missing edges stay absent.")
                stage("Stays fixed", "Cell and model contracts", "Selected cell IDs, input/readout mapping, topology mask, LIF constants, heatmap rule and stored word targets. Learned edge signs are not fixed neurotransmitter physiology.")
            }
            Text("Full validation runs at epoch end on the saved validation split. Held-out Test is separate. Compare the visual patch, shuffled control and dense LIF control on matched splits and vocabulary; no speed, energy or accuracy advantage is assumed.")
                .font(Typo.body).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var objectiveTitle: String {
        guard let config = recordedTraining else { return "Configured InfoNCE or cosine embedding loss" }
        switch config.lossFunction {
        case .contrastive:
            return "InfoNCE · temperature \(config.contrastiveTemperature) · label smoothing \(config.labelSmoothing)"
        case .cosine: return "Cosine embedding loss"
        case .crossEntropy: return "Unsupported objective for Visual SNN v1"
        }
    }
    private var optimizerTitle: String {
        guard let config = recordedTraining else { return "Surrogate gradients · configured learning rate and batch size" }
        return "Surrogate gradients · Adam configured LR \(config.learningRate) · batch \(config.batchSize)"
    }

    private func provenanceSection(_ graph: VisualSNNGraph) -> some View {
        section("Source and model boundary") {
            Text(graph.version == 1 ? "This is a derived, incomplete visual-motion motif. Photoreceptor dynamics and the downstream central-brain/motor network are not included. CT1 is a point-neuron approximation, and some cell columns are inferred from connectivity." : "This derived extension preserves the original visual inputs and adds visual-projection recipients and central cells. It is not a complete visual pathway or whole-brain simulation. Its readout is an artificial task choice; additional neurons do not guarantee better accuracy.")
                .font(Typo.body).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Text("Output incoming source weight: \(graph.boundary["outputIncomingRetainedWeight"] ?? 0) retained · \(graph.boundary["outputIncomingOmittedWeight"] ?? 0) omitted")
                .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
            Text("Boundary weights describe the original patch's source synapse-count sums, not physiological currents or current trained weights.")
                .font(Typo.caption).foregroundStyle(Palette.textTertiary).fixedSize(horizontal: false, vertical: true)
            Text(graph.attribution).font(Typo.caption).foregroundStyle(Palette.textTertiary).fixedSize(horizontal: false, vertical: true)
            Link("Explore the full MaleCNS connectome ↗", destination: URL(string: "https://male-cns.janelia.org/")!)
                .font(Typo.callout).frame(minHeight: Metrics.touchTarget)
            Link("Visual ON/OFF pathway research ↗", destination: URL(string: "https://elifesciences.org/articles/40025")!)
                .font(Typo.callout).frame(minHeight: Metrics.touchTarget)
        }
    }

    private func metric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(Typo.caption).foregroundStyle(Palette.textSecondary)
            Text(value.formatted()).font(Typo.monoMetric)
        }
    }
    private func columnTitle(_ title: String) -> some View {
        Text(title).font(Typo.caption2).foregroundStyle(Palette.textSecondary).frame(maxWidth: .infinity)
    }
    private func legend(_ title: String, _ color: Color) -> some View {
        HStack(spacing: Spacing.xs) { Circle().fill(color).frame(width: Metrics.statusDot, height: Metrics.statusDot); Text(title) }
    }
    private func flowArrow() -> some View {
        Image(systemName: "arrow.down").font(Typo.caption).foregroundStyle(Palette.textTertiary)
            .frame(maxWidth: .infinity).accessibilityHidden(true)
    }
    private func stage(_ title: String, _ detail: String, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(title).font(Typo.headline).foregroundStyle(Palette.accentBlue).fixedSize(horizontal: false, vertical: true)
            Text(detail).font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
            Text(explanation).font(Typo.body).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }.padding(Spacing.md).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Radius.card))
    }
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text(title).font(Typo.title2).fixedSize(horizontal: false, vertical: true)
            content()
        }.padding(Spacing.lg).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.panel))
    }
}

private struct FlyCNSLocationView: View {
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Canvas { context, size in
                    func ellipse(_ x: Double, _ y: Double, _ w: Double, _ h: Double, selected: Bool = false) {
                        let rect = CGRect(x: size.width*x, y: size.height*y, width: size.width*w, height: size.height*h)
                        let path = Path(ellipseIn: rect)
                        context.fill(path, with: .color(selected ? Palette.accentFill : Palette.surfaceRaised))
                        context.stroke(path, with: .color(selected ? Palette.accent : Palette.borderStrong), lineWidth: Metrics.borderWidth)
                    }
                    // Diagram coordinates only; no measured anatomy is implied.
                    ellipse(0.04,0.18,0.26,0.42)
                    ellipse(0.29,0.12,0.42,0.47)
                    ellipse(0.70,0.18,0.26,0.42)
                    ellipse(0.41,0.58,0.18,0.29)
                    ellipse(0.75,0.35,0.13,0.16,selected: true)
                    var connector = Path()
                    connector.move(to: CGPoint(x:size.width*0.5,y:size.height*0.59))
                    connector.addLine(to: CGPoint(x:size.width*0.5,y:size.height*0.66))
                    context.stroke(connector,with:.color(Palette.borderStrong),lineWidth:Metrics.networkSelectedEdgeWidth)
                }.accessibilityHidden(true)
                locationLabel("Left optic\nlobe", x:0.17,y:0.37,width:0.25,size:size)
                locationLabel("Central\nbrain", x:0.5,y:0.35,width:0.36,size:size)
                locationLabel("Right optic\nlobe", x:0.83,y:0.18,width:0.29,size:size)
                locationLabel("Ventral\nnerve cord", x:0.5,y:0.74,width:0.38,size:size)
                Text("Used motif").font(Typo.caption).foregroundStyle(Palette.accentBright)
                    .position(x:size.width*0.82,y:size.height*0.66)
                Text("Outside model").font(Typo.caption2).foregroundStyle(Palette.textTertiary)
                    .position(x:size.width*0.23,y:size.height*0.94)
            }
        }.frame(height: Metrics.visualCNSHeight)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Radius.card))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Schematic male fruit-fly central nervous system. A small right visual-motion motif is highlighted. The remaining optic lobes, central brain and ventral nerve cord are outside the model. This is not an anatomical map.")
    }
    private func locationLabel(_ title: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGSize) -> some View {
        Text(title).font(Typo.caption).multilineTextAlignment(.center).foregroundStyle(Palette.textSecondary)
            .frame(width:size.width*width).fixedSize(horizontal:false,vertical:true)
            .position(x:size.width*x,y:size.height*y)
    }
}

private struct VisualSNNNetworkPlot: View {
    let diagram: VisualSNNDiagram
    @Binding var selectedType: String?
    private var height: CGFloat {
        let rows = VisualSNNDiagram.Role.allCases.map { role in diagram.populations.filter { $0.role == role }.count }.max() ?? 1
        return CGFloat(rows) * (Metrics.touchTarget + Spacing.sm)
    }
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Canvas { context, size in
                    for connection in diagram.connections {
                        guard let source = diagram.population(connection.source), let target = diagram.population(connection.target) else { continue }
                        let from = point(source, size), to = point(target, size)
                        let outgoing = connection.source == selectedType, incoming = connection.target == selectedType
                        let color = outgoing && incoming ? Palette.accentViolet : (outgoing ? Palette.accent : (incoming ? Palette.accentBlue : Palette.textQuaternary))
                        let highlighted = outgoing || incoming
                        let bend = from.x == to.x ? size.width*0.14 : 0
                        let control = CGPoint(x:(from.x+to.x)/2+bend,y:(from.y+to.y)/2-(from == to ? Metrics.touchTarget : 0))
                        var path = Path(); path.move(to:from)
                        if from == to {
                            let loop = size.width * 0.3 * (source.role == .output ? -1 : 1)
                            path.addCurve(to:to,
                                control1:CGPoint(x:from.x+loop,y:from.y-Metrics.touchTarget),
                                control2:CGPoint(x:from.x+loop,y:from.y+Metrics.touchTarget))
                        } else { path.addQuadCurve(to:to,control:control) }
                        context.stroke(path,with:.color(color.opacity(highlighted ? Opacity.pressed : Opacity.tintFill)),
                            lineWidth:highlighted ? Metrics.networkSelectedEdgeWidth : Metrics.networkEdgeWidth)
                        if highlighted && from != to { arrow(context:&context,from:from,to:to,control:control,color:color) }
                    }
                }.accessibilityHidden(true)
                ForEach(diagram.populations) { population in
                    Button { selectedType = population.id } label: {
                        VStack(spacing: Spacing.xxs) {
                            Text(population.id).font(Typo.monoCaption)
                            Text("\(population.count) cells").font(Typo.monoSmall)
                        }.foregroundStyle(selectedType == population.id ? Palette.textPrimary : Palette.textSecondary)
                            .frame(width: max(0,size.width/3-Spacing.sm),height:Metrics.touchTarget)
                            .background(selectedType == population.id ? Palette.control : Palette.well,in:RoundedRectangle(cornerRadius:Radius.chip))
                            .overlay(RoundedRectangle(cornerRadius:Radius.chip).stroke(selectedType == population.id ? Palette.warning : roleColor(population.role),lineWidth:Metrics.borderWidth))
                    }.buttonStyle(.plain).position(point(population,size))
                        .accessibilityLabel("\(population.id), \(population.count) cells, \(roleName(population.role))")
                        .accessibilityHint("Select to inspect incoming and outgoing connections")
                        .accessibilityAddTraits(selectedType == population.id ? .isSelected : [])
                }
            }
        }.frame(height:height)
            .background(Palette.well,in:RoundedRectangle(cornerRadius:Radius.card))
    }
    private func point(_ population: VisualSNNDiagram.Population, _ size: CGSize) -> CGPoint {
        let normalized = diagram.position(population)
        return CGPoint(x:normalized.x*size.width,y:normalized.y*size.height)
    }
    private func roleColor(_ role: VisualSNNDiagram.Role) -> Color {
        switch role { case .input: return Palette.accentBlue; case .support: return Palette.borderStrong; case .output: return Palette.accentViolet }
    }
    private func roleName(_ role: VisualSNNDiagram.Role) -> String {
        switch role { case .input: return "input"; case .support: return "support"; case .output: return "readout" }
    }
    private func arrow(context: inout GraphicsContext, from: CGPoint, to: CGPoint, control: CGPoint, color: Color) {
        // Quadratic midpoint and tangent; direction is also described in the legend.
        let middle = CGPoint(x:(from.x+2*control.x+to.x)/4,y:(from.y+2*control.y+to.y)/4)
        let angle = atan2(to.y-from.y,to.x-from.x), length = Metrics.networkArrowSize
        var arrow = Path()
        arrow.move(to:middle)
        arrow.addLine(to:CGPoint(x:middle.x-length*cos(angle-Double.pi/6),y:middle.y-length*sin(angle-Double.pi/6)))
        arrow.move(to:middle)
        arrow.addLine(to:CGPoint(x:middle.x-length*cos(angle+Double.pi/6),y:middle.y-length*sin(angle+Double.pi/6)))
        context.stroke(arrow,with:.color(color),lineWidth:Metrics.borderWidth)
    }
}

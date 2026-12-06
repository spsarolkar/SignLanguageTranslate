import SwiftUI

/// Each window owns a stable claim, including idle setup and gaps between runs.
struct ForegroundKeepAwake: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { TrainingKeepAwake.shared.updateScene(scenePhase, owner: owner) }
            .onChange(of: scenePhase) { _, phase in
                TrainingKeepAwake.shared.updateScene(phase, owner: owner)
            }
            .onDisappear { TrainingKeepAwake.shared.release(owner) }
    }
}

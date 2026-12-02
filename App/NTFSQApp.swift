import SwiftUI

/// Entry point. A menu bar agent (`LSUIElement`): no Dock icon, no main window.
@main
struct NTFSQApp: App {
    @State private var model: AppModel

    init() {
        let model = AppModel(dependencies: .forApp())
        // Start at launch, not when the window first opens: the icon and the automatic
        // enable setting must work while the window is closed.
        model.start()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Image(systemName: model.menuBarState.symbolName)
                .accessibilityLabel(model.menuBarState.accessibilityLabel)
        }
        .menuBarExtraStyle(.window)
    }
}

#if DEBUG
import SwiftUI

/// Debug-only top-level menu. Single resident: a "Simulate Inbound
/// Message…" affordance that opens a dedicated window for posting
/// arbitrary plaintext to Issue #2 *as* one of the debug peers —
/// without touching our own identity. The opened window is declared
/// as a `Window` scene in `CurvyApp` so it stays open across menu
/// re-opens (rapid iteration during render-side debugging).
struct DebugCommands: Commands {
    var body: some Commands {
        CommandMenu("Debug") {
            DebugMenuContent()
        }
    }
}

private struct DebugMenuContent: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Simulate Inbound Message…") {
            openWindow(id: DebugSimulateInboundView.windowID)
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
    }
}
#endif


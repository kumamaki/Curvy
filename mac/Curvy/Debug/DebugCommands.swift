#if DEBUG
import SwiftUI

/// The Debug-only top-level menu. Persona switching is the first
/// resident; future helpers (Force Repoll, Dump Roster, etc.) land
/// here too.
struct DebugCommands: Commands {
    let session: SessionStore
    let preferences: Preferences

    var body: some Commands {
        CommandMenu("Debug") {
            Menu("Persona") {
                Button("Real Identity") {
                    session.adopt(persona: nil, preferences: preferences)
                }
                .disabled(session.activePersona == nil)
                Divider()
                ForEach(DebugPersonas.all) { persona in
                    Button(persona.displayName) {
                        session.adopt(persona: persona, preferences: preferences)
                    }
                    .disabled(session.activePersona == persona)
                }
            }
        }
    }
}
#endif


#if DEBUG
import Foundation

/// Hardcoded personas available in the Debug menu. Three fixed
/// identities — enough to test 4-way room dynamics alongside the
/// real-me identity. Keys are baked in so a relaunch lands as the
/// same Alice/Bob/Carol that the room and DM history already know.
enum DebugPersonas {
    static let all: [Persona] = [
        Persona(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "Alice (Debug)",
            privKeyB64: "debug-persona-alice"
        ),
        Persona(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            displayName: "Bob (Debug)",
            privKeyB64: "debug-persona-bob"
        ),
        Persona(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            displayName: "Carol (Debug)",
            privKeyB64: "debug-persona-carol"
        ),
    ]
}
#endif


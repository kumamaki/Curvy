#if DEBUG
import Foundation

/// A pre-baked alternative identity that Debug builds can temporarily
/// adopt in place of the real user. Each Persona carries a stable
/// userID + Curve25519 private key so the roster sees the same member
/// across launches, and DM keys derive consistently.
///
/// Test keys only — non-sensitive by definition (Debug-only code path,
/// Debug-room only, and personas have no association with real GitHub
/// accounts).
struct Persona: Equatable, Identifiable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let privKeyB64: String
}
#endif


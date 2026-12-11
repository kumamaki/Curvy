#if DEBUG
import CryptoKit
import Foundation

/// Deterministic personas available in the Debug menu. Three fixed
/// identities — enough to test 4-way room dynamics alongside the
/// real-me identity. Keys are derived from fixed labels so a relaunch
/// lands as the same Alice/Bob/Carol without embedding raw key literals.
enum DebugPersonas {
    static let all: [Persona] = [
        Persona(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "Alice (Debug)",
            privKeyB64: derivedKeyB64(label: "curvy-debug-persona-alice")
        ),
        Persona(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            displayName: "Bob (Debug)",
            privKeyB64: derivedKeyB64(label: "curvy-debug-persona-bob")
        ),
        Persona(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            displayName: "Carol (Debug)",
            privKeyB64: derivedKeyB64(label: "curvy-debug-persona-carol")
        ),
    ]

    private static func derivedKeyB64(label: String) -> String {
        let seed = Data(SHA256.hash(data: Data(label.utf8)))
        guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed) else {
            return Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
        }
        return key.rawRepresentation.base64EncodedString()
    }
}
#endif

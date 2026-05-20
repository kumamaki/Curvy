import SwiftUI

/// Single source of truth for the send-bubble animation timings.
/// Two motions need to feel like one:
///   - `scroll`   — the viewport snap-to-bottom that puts the new
///                  bubble in view after a tail insert.
///   - `entrance` — the new bubble's scale+opacity rise, played
///                  after `entranceDelay` so it lands once the
///                  viewport has finished moving.
///
/// `entranceMaxAge` is the staleness gate for an outgoing row to
/// trigger the entrance animation on first appear. Cold-loaded
/// history (rows older than this) skips the animation entirely.
///
/// The cachedRows mutation in `ChatView.handleMessagesChange` is
/// deliberately NOT wrapped in `withAnimation` — doing so lets
/// SwiftUI commit an intermediate scroll offset against LazyVStack's
/// over-estimated transient content size on tail insert, visibly
/// yanking the viewport upward (Apple Forums #685461, #741406).
enum SendAnimation {
    static let scroll: Animation = .spring(response: 0.28, dampingFraction: 0.86)
    static let entrance: Animation = .spring(response: 0.34, dampingFraction: 0.72)
    static let entranceDelay: Double = 0.2
    static let entranceMaxAge: TimeInterval = 2.0
}

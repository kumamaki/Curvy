import SwiftUI

/// Single source of truth for the send-bubble animation timings.
/// Two motions overlap to feel like one:
///   - `scroll`   — the viewport snap-to-bottom that brings the new
///                  bubble's slot into view.
///   - `entrance` — the bubble's small slide-up from `entranceOffset`
///                  to 0, fired immediately on first appear so it
///                  rides *with* the scroll, not after it.
///
/// Earlier versions delayed entrance by 200ms and animated scale +
/// opacity from (0.7, 0) — measured (see commit history) to start
/// the entrance ~100ms into the scroll spring, producing a visible
/// "viewport moves to empty space, then bubble fades in" beat. Both
/// the delay and the opacity/scale axes are gone: outgoing is *your*
/// message, it has no business fading in. Slide-from-below is the
/// only motion now.
///
/// `entranceMaxAge` gates fresh-vs-cold rows. Cold-loaded history
/// skips the animation entirely.
///
/// The cachedRows mutation in `ChatView.handleMessagesChange` is
/// deliberately NOT wrapped in `withAnimation` — doing so lets
/// SwiftUI commit an intermediate scroll offset against LazyVStack's
/// over-estimated transient content size on tail insert, visibly
/// yanking the viewport upward (Apple Forums #685461, #741406).
enum SendAnimation {
    // `.smooth` is SwiftUI's deceleration curve — purpose-built for
    // moving something a known distance to a known endpoint. Springs
    // model momentum, which is wrong for a `proxy.scrollTo` snap:
    // there's no physical "throw," just a destination. Springs at
    // damping ≈ 0.86 read as slightly soft-launch + soft-land; .smooth
    // is firm-launch + soft-land, which is the polished feel.
    static let scroll: Animation = .smooth(duration: 0.36)
    static let entrance: Animation = .spring(response: 0.30, dampingFraction: 0.78)
    static let entranceOffset: CGFloat = 12
    static let entranceMaxAge: TimeInterval = 2.0
}

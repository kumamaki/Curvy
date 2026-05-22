import AppKit
import SwiftUI

/// Single source of truth for the send-bubble animation timings.
/// Two motions ride together to feel like one:
///   - `entrance` — the bubble's coordinated emerge: opacity 0→1,
///                  scale 0.86→1.0, slide 18pt→0. Anchor flips by
///                  sender side — outgoing grow from `.bottomTrailing`
///                  (the send button corner), inbound from
///                  `.bottomLeading` — so each bubble emerges *from*
///                  its own side of the row. iMessage's spatial cue.
///   - `scroll`   — viewport glide to put the new bubble at the
///                  visible bottom. Driven via AppKit's animator on
///                  the underlying `NSScrollView` (reached via
///                  `swiftui-introspect`), NOT via
///                  `proxy.scrollTo` + `withAnimation` — SwiftUI's
///                  ScrollView on macOS 26 ignores wrapping-animation
///                  duration entirely (Apple Forums #678165, open
///                  since iOS 14, still unfixed). The AppKit interop
///                  is the only way to control duration + curve.
///
/// Entrance tuning:
///   - response 0.40 ≈ 400ms cycle. Lively cadence.
///   - damping 0.66 yields ~12% terminal overshoot — small physical
///     bounce on land, not spring-toy oscillation.
///
/// Scroll tuning:
///   - duration 0.36s matches the entrance's perceived settle time
///     (~350ms — when the spring overshoot has decayed enough that the
///     eye reads "done").
///   - easeOutCirc curve (control points 0.075, 0.82, 0.165, 1.0):
///     natural-arc deceleration, weighty, no overshoot. The viewport
///     deliberately doesn't bounce — viewports shouldn't — so the
///     curve characters of entrance (bouncy) and scroll (firm-land)
///     are intentionally different. They share an endpoint, not a
///     shape.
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
    // Bubble entrance — SwiftUI spring driving opacity/scale/offset
    // on the new MessageRow.
    static let entrance: Animation = .spring(response: 0.40, dampingFraction: 0.66)
    static let entranceScale: CGFloat = 0.86
    static let entranceOpacity: Double = 0
    static let entranceOffset: CGFloat = 18
    static let entranceMaxAge: TimeInterval = 2.0

    // Tail-follow scroll — `NSAnimationContext` parameters fed to
    // `nsScrollView.contentView.animator().setBoundsOrigin`. See
    // `ChatView.animateFollowScroll`. `scrollTimingFunction` is a
    // computed property because `CAMediaTimingFunction` is not
    // `Sendable` under Swift 6 strict concurrency — but constructing
    // one is allocation-cheap and the curve is immutable per call.
    static let scrollDuration: CFTimeInterval = 0.45
    // easeOutCubic — control points (0.33, 0, 0.67, 1.0). Balanced
    // deceleration: ~60% of motion happens in the first half of the
    // duration, ~40% in the second half. Earlier easeOutCirc
    // (0.075, 0.82, ...) was too front-loaded — 70% of motion done in
    // the first 5% of duration, then crawled. Eye saw snap, not glide.
    static var scrollTimingFunction: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.33, 0, 0.67, 1.0)
    }
}

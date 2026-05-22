# Chat scroll & send-animation: attempts log

What we've tried for `ChatView`'s tail-insert scroll choreography, in
chronological order. Each entry: **what** we did, **why**, what
**broke**, the **verdict**, and the **do-not-retry** rule. Before
proposing a new approach for any future jank, **read this file first.**

Sister documents:
- `~/.claude/skills/in-house-swift/references/lists-and-scroll.md` — the
  generalized lessons (applicable to any macOS SwiftUI chat list). When
  a finding here turns out to be a SwiftUI/macOS truth and not Curvy-
  specific, lift it there too.
- Beads: every attempt has an associated bd issue (`Curvy-XXX`).
  Closed beads carry the "why we stopped" in their close reason.

## 2026-05-21 · `withAnimation(.pushUp) { cachedRows = ... }` for tail insert

**What.** Wrapped the `cachedRows = nextRows` mutation in `withAnimation`
to get an animated row-list shift.

**Why.** Wanted the list to visibly "push up" when a new message lands —
older rows slide up, new row enters from below.

**Broke.** Viewport visibly yanked upward by ~67pt before the deferred
`proxy.scrollTo(.bottom)` snapped it back (Apple Forums #685461,
#741406). `withAnimation` permission lets SwiftUI commit an intermediate
scroll offset against LazyVStack's transient over-estimated
`contentSize` on insert.

**Verdict.** Removed the wrapper. Mutate `cachedRows` plain; drive
per-row entrance from row-local state (`entranceSettled` flipping inside
the row's own `withAnimation`) — that's a non-layout-affecting axis so
the trap doesn't fire.

**Do not retry.** Never wrap a `LazyVStack`-feeding state mutation in
`withAnimation` on macOS 26. Commit `ea52099`.

## 2026-05-21 · Inverted ScrollView (`.scaleEffect(y: -1)`)

**What.** y-flip the entire scroll list iMessage/RN-FlatList-inverted
style. New messages land at the natural scroll anchor; auto-follow
becomes a no-op.

**Why.** Industry-standard chat pattern. Would eliminate the entire
class of layout-race bugs we were burning primitives on. Bead Curvy-0z4.

**Broke.** Two ways:
1. NavigationSplitView's Liquid Glass toolbar background goes inert.
   `.scaleEffect` promotes the ScrollView content above the toolbar
   plate in z-order — `.toolbarBackgroundVisibility(_:for:)` does
   nothing in any mode (.visible/.hidden/.automatic all identical).
2. Content bleeds into the toolbar safe-area region.

Tried `.toolbarBackgroundVisibility(.hidden)` — still broken. Tried
inside-flip (`.scaleEffect` on LazyVStack only) — gesture direction
inverts because the ScrollView's scroll axis doesn't know about the
inner transform.

**Verdict.** Fully reverted. On macOS 26 with NavigationSplitView +
Liquid Glass, transform-on-ScrollView and toolbar-chrome are mutually
exclusive — the platform deliberately couples them via
`scrollEdgeEffectStyle`.

**Do not retry.** Documented in `lists-and-scroll.md` "Inverted
ScrollView" section. Bead Curvy-0z4 closed.

## 2026-05-21 · `Task.yield()` to defer `proxy.scrollTo`

**What.** `Task { @MainActor in await Task.yield(); proxy.scrollTo(...) }`
to give LazyVStack one runloop tick to put the new tail row in its
layout cache before resolving the id.

**Why.** Without the deferral, `proxy.scrollTo(id)` lands against stale
geometry — the new row isn't in the cache yet, so the proxy lands short.

**Broke.** `Task.yield()` is adaptive, not a fixed frame. Wake time grew
from ~25ms to ~440ms across rapid sends, producing visible scroll lag
— each subsequent send queued the yield behind the previous send's
spring transaction.

**Verdict.** Replaced with `Task.sleep(.milliseconds(16))` (wall-clock,
immune to main-thread load). Commit `fa888fe`. See
`concurrency.md` § "`Task.yield()` is adaptive, not a fixed frame".

**Do not retry.** `Task.yield()` for layout-pass deferral on a busy
main actor. Use a wall-clock primitive or, better, an event-driven
signal (see entry below).

## 2026-05-21 · `Task.sleep(16ms)` then screen-derived sleep

**What.** First `Task.sleep(.milliseconds(16))` (one frame at 60Hz).
Then refactored to `Task.sleep(for: .nanoseconds(1_000_000_000 / NSScreen.main?.maximumFramesPerSecond))` so the wait scales with ProMotion/120Hz.

**Why.** Replace the adaptive `Task.yield` with something deterministic.

**Broke.** `Task.sleep` on `@MainActor` only guarantees *no earlier
than*. Continuation queues behind whatever transaction main is
committing. The entrance spring (`.spring(response: 0.30)`) runs on
main right when we sleep — wake was bimodal: ~110ms when main idle,
~470ms when sleep landed mid-spring. Visible as inconsistent send
latency. Same class of bug as yield, just less aggressive.

**Verdict.** Replaced with event-driven `onScrollGeometryChange` (see
next entry). Commits `fa888fe`, `03766d8`.

**Do not retry.** Time-based sleeps on `@MainActor` for layout
deferral when there's any concurrent animation. The fundamental issue
is main-actor contention, not the timer.

## 2026-05-21 · Event-driven follow via `onScrollGeometryChange`

**What.** Arm `pendingFollowID` in `handleMessagesChange`. A secondary
`.onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height }
action: { ... }` fires `proxy.scrollTo` on the first growth tick — i.e.
the moment LazyVStack puts the new row in its layout cache. No timer,
no race.

**Why.** Structural fix. The geometry tick IS the signal we were
sleeping for. Bead Curvy-0p9.

**Broke (initially).** Calling `proxy.scrollTo` synchronously from
inside the projection action skipped animation entirely — instant
offset jump regardless of `withAnimation` wrapping. SwiftUI treats it
as a same-tick geometry response, not a scroll request. Fix: hop via
`Task { @MainActor in ... }` to escape the projection's transaction.

**Verdict.** Shipped with the Task hop. Arm → fire consistently ~25ms
(was bimodal 110/470ms). Commit `c152671`. Bead Curvy-0p9 closed.

**Do not retry.** Sync `proxy.scrollTo` from inside any geometry
callback closure (`onScrollGeometryChange` action, `GeometryReader`,
`onPreferenceChange` derived from scroll position). Always Task-hop
when you want the call to animate. Documented in `lists-and-scroll.md`
"`proxy.scrollTo` inside `onScrollGeometryChange` action skips
animation".

## 2026-05-21 · `withAnimation(.smooth(duration: 2.0))` for debug-slow scroll

**What.** Bumped `SendAnimation.scroll` to 2.0s to debug why the send
animation feels janky — expected a slow-motion glide to inspect frame-
by-frame.

**Why.** Standard debugging technique: slow the animation to see what
moves when.

**Broke.** No perceptible difference between 0.36s and 2.0s. Geometry
logs confirmed the scroll completes in ~200ms regardless of the
duration passed — `proxy.scrollTo` ignores the wrapping
`withAnimation`'s duration parameter on macOS. The wrapper is needed
to enable interpolation at all (vs. instant jump), but its duration is
silently dropped.

**Verdict.** Cannot use duration knob for debugging. Reverted to
0.36s. Documented in `lists-and-scroll.md` "`withAnimation` duration
is ignored by `proxy.scrollTo`".

**Do not retry.** Don't try to control scroll glide duration via
`withAnimation`. If you genuinely need controllable duration, the only
path is `.scrollPosition(id:)` binding (unverified — try at your own
risk).

## 2026-05-22 · Sync entrance to scroll via `shouldPlayEntrance` Bool prop

**What.** Pull entrance trigger out of `MessageRow.onAppear` (which
fires ~100ms before the scroll begins moving). Pass a derived Bool
prop (`shouldPlayEntrance: entranceTriggerID == row.id`) computed in
ChatView's body, observed via `.onChange` in MessageRow.

**Why.** Entrance and scroll were desynced — entrance played in the
"wrong" position, then viewport caught up. Goal: both motions ride
together.

**Broke (initially).** First attempt used `entranceTriggerID:
PersistentIdentifier?` directly as the prop. `.onChange(of:
PersistentIdentifier?)` in MessageRow didn't fire when ChatView's
state changed — it waited ~800ms for an unrelated rebuild before
propagating. Bizarre SwiftUI quirk specific to that type.

**Verdict.** Worked once switched to a parent-computed `Bool` prop.
The boolean comparison happens in ChatView's body, so the row
receives a primitive value whose change reliably triggers
`.onChange`. Entrance now plays ~5ms after the follow callback
fires. Commit included in the introspect refactor.

**Do not retry.** `.onChange(of: PersistentIdentifier?)` for
parent→child communication of identity matches. Compute the boolean
in the parent and pass that instead.

## 2026-05-22 · `.contentMargins(.bottom, _, .scrollContent)` animation

**What.** Animate the bottom contentMargin from `estimatedRowHeight`
→ 0 to drive a controllable-duration scroll, combined with
`defaultScrollAnchor(.bottom, for: .sizeChanges)`.

**Why.** Research lead — when content already exceeds viewport,
animating bottom margin "scrolls the resting position" over our
chosen duration.

**Broke.** Decoupled from the viewport. At 2s debug duration the
margin shrunk slowly (visible empty space below the new bubble), but
the viewport still did its hardcoded ~200ms snap independently. The
`.sizeChanges` anchor only fires on contentSize changes from DATA,
not from `.contentMargins`.

**Verdict.** Doesn't work for our goal on macOS 26.2.

**Do not retry.** Reaching for `.contentMargins` to control scroll
animation duration.

## 2026-05-22 · AppKit animator interop via swiftui-introspect (Curvy-ck6) — SHIPPED

**What.** Cache the underlying `NSScrollView` via
[`swiftui-introspect`](https://github.com/siteline/swiftui-introspect)
on first introspection, then drive the follow-scroll via AppKit's
animator proxy:

```swift
NSAnimationContext.runAnimationGroup { ctx in
    ctx.duration = 0.45
    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0, 0.67, 1.0)
    nsScrollView.contentView.animator().setBoundsOrigin(
        NSPoint(x: 0, y: newContentHeight - clipHeight + bottomInset)
    )
}
```

**Why.** SwiftUI's `proxy.scrollTo` + `withAnimation` ignores
duration on macOS 26 (Apple Forums #678165, open since iOS 14).
Every clean SwiftUI alternative (ScrollPosition, contentMargins,
transition+animation) hits the same wall. AppKit's `NSAnimationContext`
*does* honor duration — and `swiftui-introspect` lets us reach the
underlying NSScrollView without losing SwiftUI's
`scrollEdgeEffectStyle`/`defaultScrollAnchor`/`.glassEffect` integration.

**Gotchas that needed solving:**

1. **Default `.defaultScrollAnchor(.bottom)` includes `.sizeChanges`**
   in its option set, so SwiftUI auto-snaps the viewport on every
   contentSize growth — eating ~80% of our motion budget. Fix:
   `.defaultScrollAnchor(.bottom, for: .initialOffset)` (cold-load
   only).

2. **`documentView.bounds.height` lags one runloop** behind SwiftUI's
   reported `newContentHeight` right after introspect cache (off by
   ~59pt on the first send). Trust SwiftUI's geometry callback value,
   not the live AppKit read.

3. **`contentInsets.bottom` accounts for the composer overlay** —
   without it, the bubble lands behind the safeArea inset (visually
   "didn't scroll all the way to bottom").

4. **`onChange(of: PersistentIdentifier?)` doesn't propagate
   reliably** for parent→child entrance triggering. Compute the
   boolean match in the parent and pass that.

**Verdict.** SHIPPED. Cold-load lands at bottom, send-time scroll
animates the full motion budget over 0.45s with the easeOutCubic
curve, bubble entrance + viewport scroll co-terminate. Bead
Curvy-ck6.

**Do not retry.** Wrapping the entire ScrollView in
`NSViewRepresentable` (loses Liquid Glass + toolbar integration —
already cost us a day on Curvy-0z4). The introspect approach is the
right hatch.

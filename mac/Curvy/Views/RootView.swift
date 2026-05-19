import AppKit
import SwiftUI

/// Top-level router. Switches the visible screen on `SessionStore.phase`.
/// No business logic here — the store does all the work, the view just
/// reads the phase.
struct RootView: View {
    @Environment(SessionStore.self) private var session
    @Environment(MessageStore.self) private var store
    @Environment(IdentityRegistry.self) private var identityRegistry
    /// Owned here because the lifecycle matches the window. Injected
    /// into descendants via `.environment(...)` so children read it
    /// from the environment rather than being passed a binding from a
    /// distant ancestor — keeps `ConversationSidebar` / `ChatView`
    /// independent of the ownership location.
    @State private var navigation = Navigation()

    var body: some View {
        ZStack {
            switch session.phase {
            case .bootstrapping, .validating:
                BootstrapView(message: session.phase == .validating ? "Checking with GitHub…" : "Loading…")
                    .modifier(BarePhaseToolbarChrome())
            case .needsInvite:
                InviteView()
                    .modifier(BarePhaseToolbarChrome())
            case .ready:
                // No outer toolbar / visibility modifier on `.ready`.
                // Match Mail.app's pattern: let NavigationSplitView's
                // own toolbar settle into the macOS 26 default
                // (soft scroll-edge fade tracking the chat ScrollView's
                // `.softScrollEdges()`). Adding any
                // `.toolbarBackgroundVisibility` modifier at this
                // level — even `.automatic` — appears to interfere
                // with the system's auto-settle path and causes the
                // fade to vanish on first sidebar toggle / resize.
                ReadyView()
            case .error(let message):
                ErrorView(message: message)
                    .modifier(BarePhaseToolbarChrome())
            }
        }
        .environment(navigation)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowBackground())
        .navigationTitle("Curvy")
    }
}

/// Toolbar setup for the bare phases (no `NavigationSplitView`).
/// The phantom `.principal` placeholder coaxes macOS 26 into the
/// unified titlebar shape (rounded corners, inset traffic lights);
/// the explicit `.hidden` visibility gives those phases a fully
/// transparent toolbar over the window background.
///
/// Deliberately NOT applied on `.ready` — that phase relies on
/// `NavigationSplitView`'s own toolbar resolution, and any
/// `.toolbarBackgroundVisibility` modifier in the ancestor chain
/// breaks the soft scroll-edge fade after the first interaction.
private struct BarePhaseToolbarChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

/// `.ready` layout: NavigationSplitView with the conversation sidebar
/// (collapsed by default) and the active chat as the detail pane.
/// Lives in its own view so `@State` and the per-conversation
/// `openDM` task can scope cleanly without leaking into bootstrap/
/// invite phases that don't need them.
private struct ReadyView: View {
    @Environment(Navigation.self) private var navigation
    @Environment(MessageStore.self) private var store
    @Environment(IdentityRegistry.self) private var identityRegistry
    @Environment(SessionStore.self) private var session
    /// Last DM-open failure for the active conversation, surfaced as
    /// a retry affordance in the detail pane. Cleared on every new
    /// attempt; nil while the open is in-flight or has succeeded.
    @State private var openError: String?

    var body: some View {
        @Bindable var nav = navigation
        NavigationSplitView(columnVisibility: $nav.sidebarVisibility) {
            ConversationSidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        // Zero-size AppKit nudge that forces the window through a
        // second layout pass after first appear. Fixes macOS 26's
        // NSScrollView/NavigationSplitView toolbar settle bug —
        // without it, the toolbar paints its fallback material
        // strip on cold launch until any user gesture forces a
        // layout. See FB21850950 + WWDC25 session 310.
        .background(ToolbarSettleNudge().frame(width: 0, height: 0))
        // Whenever the active conversation flips to a DM that doesn't
        // yet have a poller, spin one up. The result mutates `store.
        // pollers` (Observable), so the detail view re-renders once
        // the poller exists.
        .task(id: navigation.activeConversationID) {
            openError = nil
            await ensureActivePoller()
        }
    }

    @ViewBuilder private var detail: some View {
        if let poller = store.poller(for: navigation.activeConversationID) {
            ChatView(poller: poller, title: title(for: navigation.activeConversationID))
                // Force a fresh ChatView when the conversation flips —
                // `@Query`'s predicate is captured at init time, so
                // reusing the view instance against a new poller would
                // silently keep showing the previous conversation's
                // messages. Re-identifying tears it down + rebuilds.
                .id(poller.conversationID)
        } else if let openError {
            openFailureView(error: openError)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("Opening conversation…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func openFailureView(error: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.orange)
            Text("Couldn't open this conversation")
                .font(.title3.weight(.semibold))
            Text(error)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Try again") {
                Task {
                    openError = nil
                    await ensureActivePoller()
                }
            }
            .controlSize(.large)
        }
        .padding(40)
    }

    private func title(for conversationID: String) -> String {
        if conversationID == ConversationID.room { return "Curviez" }
        guard let peerID = store.peerUserID(for: conversationID),
              let peer = identityRegistry.lookup(userID: peerID)
        else { return "DM" }
        return peer.displayName
    }

    private func ensureActivePoller() async {
        let convID = navigation.activeConversationID
        if convID == ConversationID.room { return }
        if store.poller(for: convID) != nil { return }
        guard let myUserID = session.myUserID else {
            openError = "Identity not loaded yet — try again in a moment."
            return
        }
        guard let peer = identityRegistry.roster(excluding: myUserID)
            .first(where: { ConversationID.dm(myUserID, $0.userID) == convID })
        else {
            openError = "Peer's identity hasn't been received yet."
            return
        }
        do {
            _ = try await store.openDM(with: peer)
        } catch {
            AppLog.session.error("openDM failed: \(error.localizedDescription, privacy: .public)")
            openError = error.localizedDescription
        }
    }
}

/// Liquid Glass-friendly window background. Three layers, back to
/// front: solid `.background`, a barely-there brand wash, and a tiled
/// film-grain pattern. Grain uses normal compositing (no blend mode)
/// so dark flecks register on light backgrounds and light flecks on
/// dark — works in both appearances without conditional logic.
private struct WindowBackground: View {
    var body: some View {
        Rectangle()
            .fill(.background)
            .overlay {
                LinearGradient(
                    colors: [Color.curvyBrand.opacity(0.04), Color.curvyBrandSoft.opacity(0.015)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .overlay {
                GrainOverlay()
                    .allowsHitTesting(false)
            }
            .ignoresSafeArea()
    }
}

/// Film grain rendered once at process start into a fixed-size bitmap
/// and tiled across the window. The original `Canvas`-per-frame
/// approach paid ~35k 1pt fills on every resize tick — most painfully
/// visible during the NavigationSplitView sidebar reveal, which can
/// grow the window if the default frame is narrower than sidebar +
/// detail minimum. Tiling a cached image makes resize cost flat.
private struct GrainOverlay: View {
    var body: some View {
        Image(nsImage: Self.tile)
            .resizable(resizingMode: .tile)
            .opacity(0.10)
    }

    /// 256×256 tile, ~4.7k flecks at the same one-fleck-per-14-sq-pt
    /// density. Stretching the tile would shimmer; `.tile` keeps the
    /// fleck size 1pt at every window size. Computed once per process.
    private static let tile: NSImage = {
        let size = CGSize(width: 256, height: 256)
        let renderer = ImageRenderer(content: GrainTile(size: size))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage ?? NSImage(size: size)
    }()
}

private struct GrainTile: View {
    let size: CGSize

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            let count = Int(size.width * size.height / 14)
            var rng = SeededGenerator(seed: 0xCAFE_BABE_F00D_BEEF)
            for _ in 0..<count {
                let x = CGFloat.random(in: 0..<size.width, using: &rng)
                let y = CGFloat.random(in: 0..<size.height, using: &rng)
                let alpha = Double.random(in: 0.18...0.55, using: &rng)
                let isLight = Bool.random(using: &rng)
                let color = Color(white: isLight ? 1.0 : 0.0, opacity: alpha)
                context.fill(
                    Path(CGRect(x: x, y: y, width: 1, height: 1)),
                    with: .color(color)
                )
            }
        }
        .frame(width: size.width, height: size.height)
    }
}

/// xorshift64 — small, deterministic, fine for visual noise. Don't
/// use this for anything cryptographic; it's here so the grain pattern
/// is the same every launch instead of reshuffling each time.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0xDEAD_BEEF : seed
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

private struct BootstrapView: View {
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ErrorView: View {
    let message: String
    @Environment(SessionStore.self) private var session

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.orange)
            Text("Something went sideways")
                .font(.title2.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Start over") {
                session.signOut()
            }
            .adaptiveGlassProminent()
            .controlSize(.large)
        }
        .padding(40)
    }
}

/// Bridges to AppKit to force the window through a second layout pass
/// shortly after first appear. AppKit-native apps get this for free
/// via `NSWindow.windowDidUpdate` -> `NSToolbar.validateVisibleItems()`,
/// which is why Mail.app's title-bar settles in ~1 second on cold
/// launch without user input. SwiftUI's `WindowGroup` doesn't fire that
/// validation eagerly, so on macOS 26 with `NavigationSplitView`
/// detail content that isn't geometry-stable on first pass, the
/// `NSScrollView` registration with the title-bar floating-elements
/// layer is skipped and the toolbar paints its fallback material strip
/// instead of yielding to the scroll-edge effect — until any later
/// layout invalidation (sidebar toggle, resize, click) re-runs
/// registration. See FB21850950 and WWDC25 session 310 "Build an
/// AppKit app with the new design" for the scroll-edge-effect
/// ownership model.
///
/// Two nested `DispatchQueue.main.async` calls: the outer waits for
/// the NSView to attach to a window, the inner waits one more runloop
/// tick so the first layout pass has committed before we invalidate
/// it.
private struct ToolbarSettleNudge: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // Programmatically resize the window by 1pt and back on the
        // next runloop tick. This is the literal mechanism that the
        // user's manual resize uses to force macOS 26 to re-run the
        // NSScrollView <-> title-bar adjacency registration that the
        // bug skips on first pass. `validateVisibleItems()` and
        // `tile()` were not enough — only a real frame change
        // triggers the registration path. FB21850950.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard let window = view.window else { return }
            let frame = window.frame
            window.setFrame(frame.insetBy(dx: 0, dy: -1), display: false)
            window.setFrame(frame, display: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

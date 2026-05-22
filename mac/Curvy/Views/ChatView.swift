import AppKit
import SwiftData
import SwiftUI
import SwiftUIIntrospect
import UniformTypeIdentifiers

/// The room. Top is the window's `.toolbar` (title + status subtitle
/// + sign-out); middle is the scrolling message list with bubbles
/// fed by `@Query`; bottom is the composer attached via
/// `.safeAreaInset` so the message content can scroll under the
/// composer's material edge.
///
/// All polling and sending lives in `MessageStore`. This view reads
/// from the cache, derives `isMine` from the current display name,
/// and posts user input through `store.send`.
struct ChatView: View {
    @Environment(SessionStore.self) private var session
    @Environment(MessageStore.self) private var store
    @Environment(UpdateMonitor.self) private var updateMonitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Query private var messages: [CachedMessage]
    /// Per-conversation poller for the room (or DM) this view is
    /// showing. Wired by the parent `RootView` from the active
    /// `Navigation.activeConversationID`.
    let poller: ConversationPoller
    /// Optional human label for the conversation (peer's display name
    /// for DMs, "Curviez" for the main room). Used for the title bar.
    let title: String

    init(poller: ConversationPoller, title: String) {
        self.poller = poller
        self.title = title
        let convID = poller.conversationID
        _messages = Query(
            filter: #Predicate<CachedMessage> { $0.conversationID == convID },
            sort: [SortDescriptor(\CachedMessage.createdAt)]
        )
    }

    @State private var draftText: String = ""
    @State private var imageDraft: ImagePipeline.Prepared?
    @State private var replyingTo: CachedMessage?
    // Imperative scroll API for jump-to-latest, jump-to-parent, and
    // post-prepend restore. Initialized to `.bottom` so the very first
    // External scroll requests (scene resume, jump-to-latest,
    // jump-to-parent) route through this state. The onChange inside
    // ScrollViewReader consumes it and calls proxy.scrollTo.
    @State private var externalScroll: ExternalScrollRequest?
    // Single source of truth for scroll position. Flips at end of
    // each user-driven scroll gesture (`onScrollPhaseChange`) by
    // reading the live gap snapshot against `tailSlackThreshold`.
    // Programmatic scrolls (.animating phase) never touch it.
    // Explicit "back to tail" actions (send, pill tap, scene resume)
    // flip it false directly. Auto-follow gates on this; the pill
    // unread counter is reset whenever it flips false.
    @State private var isInScrollback: Bool = false
    // Live gap (contentSize.h - offset.y - container.h), written
    // every geometry tick from the projection closure. Read at
    // end-of-gesture to set `isInScrollback`, since the projection's
    // boolean output only emits on threshold transitions and would
    // miss scrolls that stay inside the scrolled-away zone.
    @State private var currentBottomGap: CGFloat = 0
    // Flips true the first time `cachedRows` becomes non-empty. Used to
    // gate the push-up animation (the initial cold-load shouldn't
    // animate — it's not an insert, it's the world appearing) and the
    // jump-to-latest pill (which would otherwise flash on cold load
    // before scroll geometry settles).
    @State private var didSeed: Bool = false
    // Counter for the "↓ N new" pill. Incremented when a bubble
    // lands while the user is in scrollback. Reset at every
    // user-intent moment that says "I'm caught up": pill tap, send,
    // gesture-end near bottom, scene resume when not in scrollback.
    @State private var unreadInScrollback: Int = 0
    // Snapshotted on scene leaving `.active`. On resume, if the user
    // was at the tail when they left, re-snap to latest. Otherwise
    // leave their scroll position alone — they were reading older
    // messages.
    @State private var wasAtTailAtBackground: Bool = true
    // Drives the brief (~1s) flash on a parent message after the user
    // taps a reply chip to jump to it. Each row compares its own id
    // against this and renders a transient highlight overlay when they
    // match.
    @State private var highlightedID: PersistentIdentifier?
    @State private var shakeTrigger: Int = 0
    @State private var isDropTargeted: Bool = false
    @State private var cachedRows: [RowItem] = []
    @State private var cachedKnownSenders: [String] = []
    // Set just before triggering `loadOlderMessages()` to the ID of the
    // top-most visible row. After the prepend lands, `handleMessages-
    // Change` scrolls back to this row so the user's reading position
    // stays stable.
    @State private var needsScrollRestoreID: PersistentIdentifier?
    // Armed in `handleMessagesChange` when a tail insert wants
    // auto-follow; fired by `onScrollGeometryChange` once
    // `contentSize.height` grows (= LazyVStack put the new row in its
    // layout cache). Replaces a Task.sleep-based pacing primitive that
    // starved when the entrance spring kept the main actor busy.
    @State private var pendingFollowID: PersistentIdentifier?
    // Set inside the follow callback at the moment we kick off
    // `proxy.scrollTo`. Each `MessageRow` watches this and plays its
    // entrance only when this matches its own id — entrance and scroll
    // then ride together instead of the entrance playing ~100ms before
    // the viewport catches up.
    @State private var entranceTriggerID: PersistentIdentifier?
    // Stamped the first time we cold-seed `cachedRows`. Every message
    // whose `sentAt` is older than this was already in the room when
    // we opened it — those rows should never play the entrance spring
    // even if their `sentAt` is within the 2-second freshness window
    // (common when a friend posts moments before we launch). Real
    // inserts that land after seeding have `sentAt > coldSeedAt` and
    // light up `isFreshInsert` in `messageRowView`.
    @State private var coldSeedAt: Date?
    // Cached AppKit handle to the SwiftUI ScrollView's underlying
    // `NSScrollView`. Captured via `.introspect` in `messageList`.
    // Drives the follow-scroll via `NSAnimationContext` so we can
    // control duration and curve — `proxy.scrollTo` + `withAnimation`
    // ignores both on macOS 26 (Apple Forums #678165, open since
    // iOS 14). Nil until first introspection fires; the
    // `animateFollowScroll` helper falls back to `proxy.scrollTo`
    // so the app still works if introspect regresses on a future
    // macOS.
    @State private var introspectedScrollView: NSScrollView?

    /// Shared namespace for the reaction "stick" animation. Picker
    /// emojis publish a matched-geometry source keyed by
    /// `(targetID, emoji)`; the badge that lands on the bubble corner
    /// publishes the matching destination. SwiftUI animates the emoji
    /// between them — same motion iMessage uses on tapback landing.
    @Namespace private var reactionNamespace

    /// Bumped by `send()` to retrigger the composer's send-button
    /// pulse animation — a tinted Circle behind the icon that scales
    /// up and fades. Cheap visual ack of the tap that doesn't depend
    /// on cross-view matched-geometry, which we tried and abandoned
    /// (sources de-syncing with destinations + scroll-perf regression).
    @State private var sendPulseTick: Int = 0

    private let pipeline = ImagePipeline()

    /// Slack zone below which the user is considered "at the tail".
    /// Generous on purpose: when new bubbles arrive while the user
    /// scrolls down, the content height grows under their gesture
    /// (image rows reflowing to final intrinsic size), so the gap
    /// often settles 40-60pt above zero even when the user perceives
    /// themselves at the bottom. Anything tighter than that strands
    /// the unread pill.
    private static let tailSlackThreshold: CGFloat = 80

    /// Async wait of approximately one display frame on the active
    /// screen. Used as a pacing primitive between mutating `cachedRows`
    /// and `proxy.scrollTo` — LazyVStack needs one layout pass to put
    /// the new tail row into its geometry cache, and `proxy.scrollTo`
    /// snapshots that cache at call time. Reading `maximumFramesPerSecond`
    /// scales with ProMotion / external 120Hz displays (~8ms there)
    /// rather than the universal 16ms convention which assumes 60Hz.
    @MainActor
    private static func sleepOneFrame() async {
        let fps = NSScreen.main?.maximumFramesPerSecond ?? 60
        try? await Task.sleep(for: .nanoseconds(1_000_000_000 / fps))
    }

    var body: some View {
        messageList
            // 16pt of breathing room between the last scrollable row
            // and the composer — OUTSIDE the scroll content, so
            // `proxy.scrollTo(id, anchor: .bottom)` still lands the
            // row's bottom flush with the viewport bottom (an inner
            // `.padding(.bottom)` would silently consume the gap).
            .safeAreaInset(edge: .bottom, spacing: 16) {
                MessageComposer(
                    draftText: $draftText,
                    imageDraft: $imageDraft,
                    replyingTo: $replyingTo,
                    shakeTrigger: shakeTrigger,
                    knownSenders: cachedKnownSenders,
                    sendPulseTick: sendPulseTick,
                    onSend: send,
                    onPickError: { _ in shakeTrigger += 1 },
                    onLoadURL: preparePicked(url:),
                    onLoadProviders: handleProviders(_:)
                )
            }
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                handleProviders(providers)
                return true
            }
            .overlay {
                if isDropTargeted {
                    dropZoneOverlay
                }
            }
            .background(DisableTextFieldDrops())
            .animation(
                reduceMotion ? .linear(duration: 0) : .smooth(duration: 0.18),
                value: isDropTargeted
            )
            .navigationTitle(title)
            .navigationSubtitle(statusSubtitle)
            // Tiny indeterminate spinner that shows while `pollOnce` is
            // awaiting the GitHub response. Visible signal that the app
            // is actively checking for new messages — separate from the
            // Live/Offline subtitle which tracks the loop's *health*,
            // not each tick.
            //
            // Anchored top-trailing on the chat surface, then negatively
            // offset up so it visually lands inside the window toolbar
            // band. We do this instead of `.toolbar { ToolbarItem }`
            // because macOS 26 auto-wraps toolbar items in a glass
            // capsule we couldn't kill cleanly — the offset trick keeps
            // it bg-free while still living "in the topbar".
            .overlay(alignment: .topTrailing) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .scaleEffect(1.1)
                    .opacity(poller.isRefreshing ? 1 : 0)
                    .animation(.easeInOut(duration: 0.18), value: poller.isRefreshing)
                    .padding(.trailing, 16)
                    .offset(y: -36)
                    .allowsHitTesting(false)
            }
            .task {
                poller.markRead()
            }
            // Window regaining focus is the canonical "user is reading
            // again" signal. Bumps the watermark, clears the badge,
            // dismisses any banners still sitting in Notification
            // Center.
            .onChange(of: scenePhase) { _, new in
                if new == .active {
                    poller.markRead()
                    poller.kickPoll()
                    // Re-snap to the latest only if the user was at
                    // the bottom when they left. id-based scrollTo
                    // (not edge:) so LazyVStack materializes the
                    // target row — same fix as the cold-load seed.
                    // Animations disabled: the user is already
                    // looking at the screen on resume, a sudden
                    // scroll would feel jarring.
                    if wasAtTailAtBackground, let lastID = cachedRows.last?.id {
                        isInScrollback = false
                        unreadInScrollback = 0
                        externalScroll = ExternalScrollRequest(id: lastID, anchor: .bottom, animated: false)
                    }
                } else {
                    wasAtTailAtBackground = !isInScrollback
                }
            }
    }

    /// Window-spanning drop affordance. Shown when the user is
    /// dragging an image anywhere over the chat. The dashed inset
    /// echoes Mail.app's "drop to attach" visual; the frosted backdrop
    /// dims the message list so the user knows the drop is the
    /// dominant interaction right now. `.allowsHitTesting(false)` is
    /// critical — without it, the overlay's NSView would steal the
    /// drop from the parent's `.onDrop`.
    private var dropZoneOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)

            VStack(spacing: 16) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(.primary)

                VStack(spacing: 4) {
                    Text("Drop to attach")
                        .font(.system(size: 22, weight: .semibold))
                    Text("Encrypted before it leaves your Mac")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: CurvyRadius.input, style: .continuous)
                .strokeBorder(.secondary, style: StrokeStyle(lineWidth: 2.5, dash: [10, 6]))
                .padding(14)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Title-bar subtitle that doubles as a connection indicator.
    /// Replaces the (redundant for a one-room app) repo slug with a
    /// coloured Live / Offline text — green when the polling loop
    /// is healthy, orange when it's hit an error and is backing off.
    private var statusSubtitle: Text {
        if case .error = poller.status {
            return Text("Offline").foregroundStyle(.orange)
        }
        return Text("Live").foregroundStyle(.green)
    }

    /// Pre-compute one row spec per non-reaction message before the
    /// `ForEach` runs. Reaction rows get folded out of the bubble list
    /// here and reattached as a `MessageReactions` aggregate on the
    /// row their `reactionTargetID` points at.
    ///
    /// Keying RowItem by `persistentModelID` (rather than the GitHub
    /// `id`) keeps view identity stable when `MessageStore.send`
    /// updates a pending row's `id` in place — no view re-creation,
    /// no flicker.
    /// Distinct sender names across the live message list, plus the
    /// local user. Used as the input set for the body-text mention
    /// resolver — both for receiver-side highlight (here) and as a
    /// snapshot the composer reads to filter the autocomplete picker.
    /// Reading `messages` registers the SwiftData dependency, so any
    /// new sender lights up as soon as their first message lands in
    /// the cache.
    private var knownSenders: [String] {
        var set = Set(messages.map(\.sender))
        set.insert(store.displayName)
        set.remove("")
        return set.sorted()
    }

    private func buildRows() -> [RowItem] {
        let interval = AppLog.signposter.beginInterval("rows.build", "n=\(messages.count)")
        defer { AppLog.signposter.endInterval("rows.build", interval) }
        let myName = store.displayName
        let senders = knownSenders
        // Handle map is the same for every row in this snapshot, so
        // we derive it once and lift the per-row work to a dictionary
        // lookup. Authoritative `msg.mentions` (full names from the
        // wire) gets paired with handles via this same map so the
        // renderer can highlight whichever form was typed.
        let handleMap = MentionResolver.handles(for: senders)

        var bubbleMessages: [CachedMessage] = []
        var reactionRows: [CachedMessage] = []
        for msg in messages {
            switch msg.kind {
            case .reaction, .reactionRemove:
                reactionRows.append(msg)
            default:
                bubbleMessages.append(msg)
            }
        }

        let aggregated = aggregateReactions(rows: reactionRows)
        let byID = Dictionary(uniqueKeysWithValues: bubbleMessages.map { ($0.id, $0) })

        // Treat pending and committed states as the same group bucket
        // so the row's top padding doesn't animate from 12pt → 2pt when
        // a pending text/image commits in place. Otherwise the row
        // visibly jumps on commit — same logical message, same author.
        func bucket(_ kind: CachedMessage.Kind) -> CachedMessage.Kind {
            switch kind {
            case .pending: return .text
            case .pendingImage: return .image
            default: return kind
            }
        }

        var prev: CachedMessage?
        var rows = bubbleMessages.map { msg -> RowItem in
            defer { prev = msg }
            let isNewGroup = prev?.sender != msg.sender
                || (prev.map { bucket($0.kind) } != bucket(msg.kind))
            let replyParent = msg.replyTo
                .flatMap { Int($0) }
                .flatMap { byID[$0] }
            let targetKey = String(msg.id)
            // Authoritative when `msg.mentions` is non-nil (sender
            // resolved them at send time). Fallback rescans the body
            // against this client's known senders — covers messages
            // sent before the receiver had observed the mentioned
            // person, and any client where the sender's cache was
            // empty when they typed `@Name`.
            let resolved: [MentionMatch] = msg.mentions.map { names in
                names.map { name in
                    MentionMatch(name: name, handle: handleMap[name] ?? name)
                }
            } ?? MentionResolver.resolve(in: msg.body, against: senders)
            // Show a date separator before the first message and whenever
            // the calendar day changes.
            let separatorDate: Date?
            if let prev {
                let sameDay = Calendar.current.isDate(msg.sentAt, inSameDayAs: prev.sentAt)
                separatorDate = sameDay ? nil : msg.sentAt
            } else {
                separatorDate = msg.sentAt
            }
            return RowItem(
                message: msg,
                isMine: msg.kind != .weird && msg.sender == myName,
                isNewGroup: isNewGroup,
                isLastInGroup: false,
                replyTarget: replyParent,
                reactions: aggregated[targetKey] ?? .empty(targetID: targetKey),
                mentionResolutions: resolved,
                separatorDate: separatorDate
            )
        }
        // Second pass: set isLastInGroup by looking one step ahead.
        // A row is last when the next row is from a different sender
        // (or kind group), or when there is no next row.
        for i in rows.indices {
            let next = rows.indices.contains(i + 1) ? rows[i + 1] : nil
            rows[i].isLastInGroup = next == nil
                || next!.message.sender != rows[i].message.sender
                || bucket(next!.message.kind) != bucket(rows[i].message.kind)
        }
        return rows
    }

    /// Fold raw `.reaction` / `.reactionRemove` rows into per-target
    /// `MessageReactions` aggregates. A reaction is "live" iff no
    /// matching `.reactionRemove` (same sender + same emoji + same
    /// target) carries a strictly-newer `sentAt`. Per (sender, emoji),
    /// only the most recent live reaction counts — a sender who
    /// reacted, removed, then re-reacted shows up once.
    private func aggregateReactions(rows: [CachedMessage]) -> [String: MessageReactions] {
        var reactionsByTarget: [String: [CachedMessage]] = [:]
        var removesByTarget: [String: [CachedMessage]] = [:]
        for r in rows {
            guard let tid = r.reactionTargetID else { continue }
            if r.kind == .reaction {
                reactionsByTarget[tid, default: []].append(r)
            } else {
                removesByTarget[tid, default: []].append(r)
            }
        }

        var aggregated: [String: MessageReactions] = [:]
        for (tid, reactions) in reactionsByTarget {
            let removes = removesByTarget[tid] ?? []
            // (sender|emoji) -> latest live reaction
            var liveBySig: [String: CachedMessage] = [:]
            for r in reactions {
                let killed = removes.contains { rm in
                    rm.sender == r.sender && rm.body == r.body && rm.sentAt > r.sentAt
                }
                if killed { continue }
                let sig = "\(r.sender)|\(r.body)"
                if let existing = liveBySig[sig], existing.sentAt > r.sentAt { continue }
                liveBySig[sig] = r
            }

            var byEmoji: [String: [CachedMessage]] = [:]
            for r in liveBySig.values {
                byEmoji[r.body, default: []].append(r)
            }

            let groups = byEmoji.map { (emoji, members) -> ReactionGroup in
                let sorted = members.sorted { $0.sentAt < $1.sentAt }
                return ReactionGroup(
                    emoji: emoji,
                    senders: sorted.map(\.sender),
                    earliestSentAt: sorted.first?.sentAt ?? .distantPast
                )
            }
            .sorted { $0.earliestSentAt < $1.earliestSentAt }

            aggregated[tid] = MessageReactions(targetID: tid, groups: groups)
        }
        return aggregated
    }

    /// Resolve a tapback action: send if `alreadyMine` is false, remove
    /// if true. Errors shake the composer rather than throwing —
    /// reactions are background-noise interactions, not first-class
    /// sends, so we don't want to disrupt drafts on a failed react.
    private func toggleReaction(targetID: String, emoji: String, alreadyMine: Bool) {
        Task {
            do {
                if alreadyMine {
                    try await poller.removeReaction(targetID: targetID, emoji: emoji)
                } else {
                    try await poller.sendReaction(targetID: targetID, emoji: emoji)
                }
            } catch {
                shakeTrigger += 1
            }
        }
    }

    /// Extracted out of the `ForEach` body to keep the modifier chain
    /// inside the list short enough for the type-checker. Holds the
    /// closures and matched-geometry plumbing in one place.
    private func messageRowView(for row: RowItem) -> MessageRow {
        let targetID = String(row.message.id)
        // Bubble was added AFTER cold-seed completed → it's a real
        // insert and entrance is on the table. Anything older was in
        // the snapshot we opened with, so even a friend's <2s-old
        // message gets the no-animation treatment on cold start.
        let isFreshInsert = coldSeedAt.map { row.message.sentAt > $0 } ?? false
        return MessageRow(
            message: row.message,
            isMine: row.isMine,
            showSenderLabel: row.isNewGroup,
            replyTarget: row.replyTarget,
            reactions: row.reactions,
            mentionResolutions: row.mentionResolutions,
            mySender: store.displayName,
            reactionNamespace: reactionNamespace,
            isHighlighted: highlightedID == row.id,
            isLastInGroup: row.isLastInGroup,
            isFreshInsert: isFreshInsert,
            shouldPlayEntrance: entranceTriggerID == row.id,
            onReply: { replyingTo = $0 },
            onCopy: { copy(row.message) },
            onJumpToReplyParent: jumpToParent,
            onToggleReaction: { emoji, alreadyMine in
                toggleReaction(targetID: targetID, emoji: emoji, alreadyMine: alreadyMine)
            }
        )
    }

    private var messageList: some View {
        // Scroll architecture:
        //   - `.defaultScrollAnchor(.bottom, for: .initialOffset)` —
        //     cold-load lands at the latest message, but the anchor
        //     does NOT auto-snap on contentSize growth. The plain
        //     `.defaultScrollAnchor(.bottom)` defaults to the full
        //     option set `[.initialOffset, .sizeChanges, .alignment]`
        //     — `.sizeChanges` eats most of the follow-scroll motion
        //     budget by snapping the viewport instantly when content
        //     grows, leaving our animator nothing to animate.
        //   - Auto-follow on tail insert: arm `pendingFollowID` in
        //     `handleMessagesChange`, then drive the actual scroll
        //     from the secondary `.onScrollGeometryChange` watching
        //     `contentSize.height`. Inside that action we hop via
        //     `Task` to escape the projection's transaction (otherwise
        //     animation context is dropped), then call
        //     `animateFollowScroll` — which reaches into the
        //     `NSScrollView` (cached via swiftui-introspect) and
        //     drives `contentView.animator().setBoundsOrigin(target)`
        //     inside `NSAnimationContext.runAnimationGroup`. AppKit's
        //     animator honors our duration + timing function;
        //     SwiftUI's `proxy.scrollTo` + `withAnimation(...)` does
        //     not (Apple Forums #678165, open since iOS 14).
        //   - The row mutation itself is NOT wrapped in `withAnimation` —
        //     doing so lets SwiftUI commit an intermediate scroll offset
        //     against LazyVStack's over-estimated transient content size,
        //     visibly yanking the viewport upward (Apple Forums #685461,
        //     #741406).
        //   - `ScrollViewReader` + `proxy.scrollTo` for explicit jumps:
        //     pill tap, reply chip, scene resume, pagination restore.
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(spacing: 0) {
                if poller.isLoadingOlderMessages {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                ForEach(cachedRows) { row in
                    Group {
                        if let sepDate = row.separatorDate {
                            DateSeparatorView(date: sepDate)
                        }
                        messageRowView(for: row)
                            .equatable()
                            .padding(.top, row.separatorDate != nil ? 4 : row.isNewGroup ? 20 : 1)
                    }
                    .id(row.id)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        // `.defaultScrollAnchor(_:for:)` takes a Set of options; the
        // plain `.defaultScrollAnchor(.bottom)` enables `.initialOffset
        // ∪ .sizeChanges ∪ .alignment`. The `.sizeChanges` option is
        // what auto-snaps the viewport on contentSize growth, eating
        // most of our follow-scroll motion budget. Restrict to just
        // `.initialOffset` so cold-load lands at bottom but subsequent
        // sends leave the viewport alone (our animator drives it).
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .softScrollEdges()
        // Cache the underlying NSScrollView so `animateFollowScroll`
        // can drive it via AppKit's animator proxy. The closure fires
        // multiple times during the view lifecycle; cache once via
        // identity comparison. See `introspectedScrollView`.
        .introspect(.scrollView, on: .macOS(.v15, .v26)) { nsScrollView in
            if introspectedScrollView !== nsScrollView {
                introspectedScrollView = nsScrollView
                AppLog.ui.pub("[introspect] cached NSScrollView")
            }
        }
        .onChange(of: externalScroll) { _, req in
            guard let req else { return }
            externalScroll = nil
            if req.animated {
                withAnimation(.smooth(duration: 0.3)) {
                    proxy.scrollTo(req.id, anchor: req.anchor)
                }
            } else {
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { proxy.scrollTo(req.id, anchor: req.anchor) }
            }
        }
        // Key on (count, last?.id) so the change detector reads two O(1)
        // scalars instead of walking every comment on every body pass.
        // Count catches inserts (including middle inserts from out-of-
        // order polling); last?.id catches in-place id rotation
        // (pending → committed) on the most recent row, which is the
        // only mutation path that doesn't bump count.
        .onChange(of: MessagesChangeKey(count: messages.count, lastID: messages.last?.id), initial: true) { _, _ in
            handleMessagesChange(proxy: proxy)
        }
        .onChange(of: store.displayName) { _, _ in
            cachedRows = buildRows()
            cachedKnownSenders = knownSenders
        }
        .onScrollGeometryChange(for: ScrollEdgeState.self) { geometry in
            scrollEdgeState(geometry)
        } action: { _, snap in
            handleScrollEdgeState(snap)
        }
        // Event-driven auto-follow: fires `proxy.scrollTo` the moment
        // LazyVStack's contentSize reflects the new tail row in its
        // layout cache. Action only runs on actual height deltas, so
        // ordinary scroll gestures don't trip it. The pendingFollowID
        // gate ensures we only react to deltas we caused.
        .onScrollGeometryChange(for: CGFloat.self) { geom in
            geom.contentSize.height
        } action: { oldHeight, newHeight in
            guard let id = pendingFollowID, newHeight > oldHeight else { return }
            pendingFollowID = nil
            // Hop out of the projection action — calling AppKit's
            // animator (or the SwiftUI proxy fallback) directly inside
            // an `onScrollGeometryChange` action runs inside its
            // transaction and the animation curve is dropped.
            Task { @MainActor in
                entranceTriggerID = id
                animateFollowScroll(toRowID: id, newContentHeight: newHeight, proxy: proxy)
            }
        }
        .onScrollPhaseChange { old, new in
            // Update `isInScrollback` and dismiss the pill at end of
            // each user-driven gesture. macOS user-driven phases are
            // `.interacting` (drag) and the post-release
            // `.decelerating`; programmatic scrolls go through
            // `.animating`, which we exclude so our own proxy.scrollTo
            // doesn't trip the gate. Reading `currentBottomGap` here
            // — not a derived boolean from the projection — because
            // the projection's threshold-only diffing misses scrolls
            // that stay inside the scrolled-away zone.
            let endedUserScroll = (old == .interacting || old == .decelerating) && new == .idle
            guard endedUserScroll else { return }
            let nowInScrollback = currentBottomGap > Self.tailSlackThreshold
            if isInScrollback != nowInScrollback {
                AppLog.ui.pub("[intent] \(isInScrollback) → \(nowInScrollback) (gap=\(Int(currentBottomGap))pt)")
                isInScrollback = nowInScrollback
            }
            if !nowInScrollback, unreadInScrollback != 0 {
                unreadInScrollback = 0
            }
        }
        .task(id: highlightedID) { await clearHighlightAfterDelay() }
        // Pill + update overlays carry their own .animation modifiers
        // so the curves don't apply to the scrolling row content. An
        // .animation on the ScrollView itself would let every frame
        // delta inside the row list ride the pill's spring curve.
        .overlay(alignment: .bottom) {
            jumpToLatestOverlay
                .animation(
                    reduceMotion ? .linear(duration: 0) : .spring(response: 0.32, dampingFraction: 0.85),
                    value: pillVisible
                )
        }
        .overlay(alignment: .top) {
            updateAvailableOverlay
                .animation(
                    reduceMotion ? .linear(duration: 0) : .spring(response: 0.3, dampingFraction: 0.78),
                    value: updateMonitor.updateAvailable
                )
        }
        } // ScrollViewReader
    }

    /// Whether the jump-to-latest pill should be on screen this tick.
    /// Pulled out as a computed property because driving the pill's
    /// container `.animation` modifier off a multi-clause boolean
    /// expression inline confuses the type-checker on the
    /// already-long modifier chain.
    private var pillVisible: Bool {
        // Single clause: unread can only be > 0 while the user is
        // away (we control all increment/reset sites), so the counter
        // alone is sufficient. No need to AND with a geometry signal.
        unreadInScrollback > 0
    }

    @ViewBuilder
    private var updateAvailableOverlay: some View {
        if updateMonitor.updateAvailable {
            UpdateAvailablePill { updateMonitor.checkForUpdates() }
                .padding(.top, 0)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// Floating chip that appears in scrollback when new bubbles
    /// arrive. Tap jumps to the latest. Wrapped in `.transition` so
    /// the parent `.animation(value: pillVisible)` modifier gets a
    /// proper enter/exit motion rather than a hard cut.
    @ViewBuilder
    private var jumpToLatestOverlay: some View {
        if didSeed, pillVisible {
            JumpToLatestPill(count: unreadInScrollback) {
                jumpToLatest()
            }
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// Animates the viewport to put `id`'s bottom at the visible
    /// bottom, using AppKit's animator proxy so we can control the
    /// scroll duration and timing function. SwiftUI's
    /// `proxy.scrollTo` + `withAnimation` ignores both on macOS 26
    /// (Apple Forums #678165), which we proved empirically by
    /// running the same call at 0.36s and 2.0s with identical visible
    /// motion. AppKit's `NSAnimationContext` *does* honor duration.
    ///
    /// Fallback: if `introspectedScrollView` is nil (introspect
    /// hasn't fired yet, or regressed on a future macOS), defers to
    /// the SwiftUI proxy path. Behavior degrades gracefully to the
    /// platform's ~200ms internal curve instead of failing.
    @MainActor
    private func animateFollowScroll(
        toRowID id: PersistentIdentifier,
        newContentHeight: CGFloat,
        proxy: ScrollViewProxy
    ) {
        guard let scrollView = introspectedScrollView else {
            AppLog.ui.pub("[follow] fallback proxy.scrollTo → \(id)")
            withAnimation(.smooth(duration: SendAnimation.scrollDuration)) {
                proxy.scrollTo(id, anchor: .bottom)
            }
            return
        }

        // Target is the settled bottom of the new content, accounting
        // for the composer's safeArea inset (`contentInsets.bottom`)
        // — without that, the bubble's layout-bottom lands at the
        // clip view's literal bottom, which is behind the composer
        // overlay.
        //
        // We use `newContentHeight` from the geometry callback rather
        // than reading `documentView.bounds.height` here — verified
        // empirically that the AppKit live value lags by one runloop
        // iteration immediately after introspect cache (off by ~59pt
        // on the first send), while the SwiftUI-reported height is
        // the settled post-layout value.
        let clipHeight = scrollView.contentView.bounds.height
        let bottomInset = scrollView.contentInsets.bottom
        let newBottomY = max(0, newContentHeight - clipHeight + bottomInset)

        AppLog.ui.pub("[follow] animate → \(id) newBottom=\(Int(newBottomY))")

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = SendAnimation.scrollDuration
            ctx.timingFunction = SendAnimation.scrollTimingFunction
            scrollView.contentView.animator().setBoundsOrigin(
                NSPoint(x: 0, y: newBottomY)
            )
        }
    }

    /// Geometry → near-top projection. As a side effect, mirrors the
    /// live bottom gap into `currentBottomGap` so end-of-gesture can
    /// read it without re-projecting. The 100pt near-top threshold
    /// triggers history pagination.
    private func scrollEdgeState(_ geometry: ScrollGeometry) -> ScrollEdgeState {
        currentBottomGap = geometry.contentSize.height
            - (geometry.contentOffset.y + geometry.containerSize.height)
        return ScrollEdgeState(nearTop: geometry.contentOffset.y < 100)
    }

    /// Single entry point for every messages-driven scroll. Phases:
    ///
    ///   1. Rebuild `cachedRows` from `messages` (no `withAnimation` —
    ///      see messageList comment for why).
    ///   2. Tail insert + not in scrollback: arm `pendingFollowID`.
    ///      The secondary `onScrollGeometryChange` fires
    ///      `proxy.scrollTo(.bottom)` when contentSize grows.
    ///   3. After history pagination: `proxy.scrollTo(anchorID, anchor: .top)`
    ///      to restore the user's reading position above the prepend.
    ///
    /// Auto-follow gates on `isInScrollback` (sticky user intent),
    /// not geometry. The end-of-gesture handler in
    /// `.onScrollPhaseChange` is the only writer outside of
    /// imperative entry points (tap, send, scene resume) — so a
    /// landing that overshoots by a few pixels can't masquerade as
    /// scrollback intent.
    @MainActor
    private func handleMessagesChange(proxy: ScrollViewProxy) {
        let interval = AppLog.signposter.beginInterval("messages.change")
        defer { AppLog.signposter.endInterval("messages.change", interval) }
        let anchorID = needsScrollRestoreID
        let previousTailID = cachedRows.last?.id
        let nextRows = buildRows()
        let nextTailID = nextRows.last?.id
        let isTailInsert = didSeed
            && previousTailID != nil
            && nextTailID != nil
            && previousTailID != nextTailID
        // Auto-follow decision: user intent (sticky), not geometry.
        // `isInScrollback` flips true only when the user actively
        // scrolls up via gesture. Cold-load landings, programmatic
        // scrolls, and animated content shifts don't touch it — they
        // can leave gap > 24pt without meaning "user is in scrollback."
        let shouldFollow = !isInScrollback

        AppLog.ui.pub("[rows] rebuild prev=\(cachedRows.count) next=\(nextRows.count) didSeed=\(didSeed) isTailInsert=\(isTailInsert) isInScrollback=\(isInScrollback) shouldFollow=\(shouldFollow)")

        let mutateInterval = AppLog.signposter.beginInterval("rows.mutate", "n=\(nextRows.count) tailInsert=\(isTailInsert)")
        // No `withAnimation` wrapper: doing so lets SwiftUI commit an
        // intermediate scroll offset against LazyVStack's over-estimated
        // transient content size on tail insert, visibly yanking the
        // viewport upward before the explicit scrollTo can catch up.
        cachedRows = nextRows
        if isTailInsert, !shouldFollow {
            unreadInScrollback += 1
        }
        cachedKnownSenders = knownSenders
        AppLog.signposter.endInterval("rows.mutate", mutateInterval)

        if !didSeed, !cachedRows.isEmpty {
            didSeed = true
            coldSeedAt = Date()
            // `.defaultScrollAnchor(.bottom, for: .initialOffset)` lands
            // against the contentSize SwiftUI knows about at first layout
            // — which under-measures when the tail row carries a sender
            // label or image whose final height the LazyVStack hasn't
            // resolved yet. The composer's `.safeAreaInset` then eats
            // the remainder, leaving the latest bubble peeking out from
            // behind the composer. Once the tail row has materialized
            // (one frame), an explicit id-based scrollTo lands flush.
            if let lastID = cachedRows.last?.id {
                Task { @MainActor in
                    await Self.sleepOneFrame()
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { proxy.scrollTo(lastID, anchor: .bottom) }
                }
            }
        }

        // Auto-follow inbound + own-send. Arm pendingFollowID and let
        // the contentSize geometry change fire the scroll once
        // LazyVStack puts the new row in its layout cache. Event-driven
        // — no main-actor sleep that starves behind the entrance spring.
        if isTailInsert, shouldFollow, let lastID = nextTailID {
            pendingFollowID = lastID
        }

        // Pagination restore: we just prepended older rows; the user
        // was reading some row that's now mid-list. proxy.scrollTo
        // it to keep their reading position stable. No auto-follow
        // interaction — they're nowhere near the bottom edge.
        if let restoreID = anchorID, cachedRows.contains(where: { $0.id == restoreID }) {
            needsScrollRestoreID = nil
            Task { @MainActor in
                await Self.sleepOneFrame()
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { proxy.scrollTo(restoreID, anchor: .top) }
            }
        }
    }

    /// Geometry tick → history pagination trigger. Scroll position
    /// (`isInScrollback`) and the unread reset are driven from
    /// `.onScrollPhaseChange` instead — projection thresholds miss
    /// scrolls that happen entirely within the scrolled-away zone,
    /// which produces a stranded pill.
    private func handleScrollEdgeState(_ snap: ScrollEdgeState) {
        // `needsScrollRestoreID == nil` prevents double-firing while the
        // previous load is still in flight (restore clears it post-prepend).
        guard didSeed,
              snap.nearTop,
              poller.hasOlderMessages,
              !poller.isLoadingOlderMessages,
              needsScrollRestoreID == nil,
              let anchorID = cachedRows.first?.id else { return }
        needsScrollRestoreID = anchorID
        Task { await poller.loadOlderMessages() }
    }

    /// Auto-clear the reply-chip-jump highlight ~1s after it lands.
    /// Bound to `.task(id: highlightedID)` so back-to-back jumps
    /// cancel the previous timer instead of piling up.
    private func clearHighlightAfterDelay() async {
        guard highlightedID != nil else { return }
        let pinned = highlightedID
        try? await Task.sleep(for: .seconds(1))
        if highlightedID == pinned {
            withAnimation(reduceMotion ? .linear(duration: 0) : .smooth(duration: 0.4)) {
                highlightedID = nil
            }
        }
    }

    /// Pill-tap action. Jump to the latest bubble with an animated
    /// scroll and dismiss the pill imperatively — we don't wait for
    /// the animated scroll to cross the 24pt threshold, since image
    /// rows reflowing during the scroll can leave it landing short.
    private func jumpToLatest() {
        guard let lastID = cachedRows.last?.id else { return }
        isInScrollback = false
        unreadInScrollback = 0
        externalScroll = ExternalScrollRequest(id: lastID, anchor: .bottom, animated: !reduceMotion)
    }

    private func jumpToParent(_ target: CachedMessage) {
        let pid = target.persistentModelID
        externalScroll = ExternalScrollRequest(id: pid, anchor: .center, animated: !reduceMotion)
        highlightedID = pid
    }

    private func send() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachedImage = imageDraft

        // Empty composer (no text, no attachment) is a silent no-op
        // — the send button is always tappable per design, but
        // pressing it with nothing to send shouldn't fire a network
        // request.
        guard !trimmed.isEmpty || attachedImage != nil else { return }

        let textToSend = draftText
        let replyID = replyingTo.map { String($0.id) }
        let captionToSend = trimmed.isEmpty ? nil : draftText

        // Snapshot then clear so the UI feels immediate. We restore
        // the snapshot on failure below.
        draftText = ""
        imageDraft = nil
        replyingTo = nil

        // Sending is an explicit "I'm here, in the conversation" act.
        // Clear scrollback intent so the optimistic row that lands
        // microseconds from now (and every reply that follows it)
        // auto-follows — even if the user was reading scrollback.
        // Also clear unread so any pending pill exits immediately.
        isInScrollback = false
        unreadInScrollback = 0

        // Visual ack of the send tap. Composer reads `sendPulseTick`
        // and replays a tinted-circle scale+fade behind the send glyph.
        // Cheap, view-local, doesn't touch SwiftData or the row list.
        sendPulseTick &+= 1
        AppLog.ui.pub("[send] tap → isInScrollback=false pulseTick=\(sendPulseTick) rows=\(cachedRows.count)")

        // Synchronous optimistic insert for the TEXT path. Hits
        // SwiftData on the same runloop tick as the tap, so the
        // `@Query`-driven `onChange` fires and the cachedRows update
        // (+ animation) happens microseconds later instead of the
        // ~50ms Task-scheduling delay we measured. Image sends still
        // go through the Task path below — they require an async
        // upload before the row should appear.
        let syncInserted: CachedMessage?
        if attachedImage == nil {
            do {
                syncInserted = try poller.insertPendingText(text: textToSend, replyTo: replyID)
                AppLog.ui.pub("[send] sync-insert ok pending.id=\(syncInserted?.id ?? 0)")
            } catch {
                AppLog.ui.pub("[send] sync-insert failed: \(error.localizedDescription)")
                draftText = textToSend
                imageDraft = attachedImage
                shakeTrigger += 1
                return
            }
        } else {
            syncInserted = nil
        }

        Task {
            do {
                if let attachedImage {
                    try await poller.sendImage(
                        prepared: attachedImage,
                        caption: captionToSend,
                        replyTo: replyID
                    )
                } else if let syncInserted {
                    try await poller.uploadPendingText(
                        syncInserted,
                        text: textToSend,
                        replyTo: replyID
                    )
                }
            } catch {
                // Restore drafts so the user doesn't lose their
                // typing or attachment, and shake the composer so the
                // failure is tactilely obvious. The store's `status`
                // reflects the underlying error in the toolbar
                // Live/Offline label.
                draftText = textToSend
                imageDraft = attachedImage
                shakeTrigger += 1
            }
        }
    }

    private func copy(_ message: CachedMessage) {
        guard message.kind == .text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.body, forType: .string)
    }

    // MARK: - Image input handlers

    /// Drag-drop and paste both deliver `[NSItemProvider]`. We pick
    /// the first provider that yields either a file URL or an NSImage
    /// and run it through the pipeline. Lives here (rather than in
    /// `MessageComposer`) so the window-wide `.onDrop` and the
    /// composer's `.onPasteCommand` / file importer all share a
    /// single code path.
    private func handleProviders(_ providers: [NSItemProvider]) {
        guard let provider = providers.first else { return }

        // GIF must be intercepted before the generic NSImage check.
        // NSImage can load GIFs but drops all frames when round-tripped
        // through loadObject — we get a static first frame. Requesting
        // raw bytes via loadDataRepresentation preserves the animation.
        if provider.hasItemConformingToTypeIdentifier(UTType.gif.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.gif.identifier) { data, error in
                guard let data, error == nil else {
                    DispatchQueue.main.async { shakeTrigger += 1 }
                    return
                }
                DispatchQueue.main.async { preparePicked(gifData: data) }
            }
            return
        }

        if provider.canLoadObject(ofClass: NSImage.self) {
            provider.loadObject(ofClass: NSImage.self) { object, error in
                if error != nil {
                    DispatchQueue.main.async { shakeTrigger += 1 }
                    return
                }
                guard let image = object as? NSImage else { return }
                DispatchQueue.main.async { preparePicked(image: image) }
            }
            return
        }

        // Fallback: treat as a file URL. Drag-from-Finder lands here.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                if error != nil {
                    DispatchQueue.main.async { shakeTrigger += 1 }
                    return
                }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                DispatchQueue.main.async { preparePicked(url: url) }
            }
        }
    }

    private func preparePicked(url: URL) {
        Task {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try self.pipeline.prepare(url: url)
                }.value
                imageDraft = prepared
            } catch {
                shakeTrigger += 1
            }
        }
    }

    private func preparePicked(gifData: Data) {
        Task {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try self.pipeline.prepare(gifData: gifData)
                }.value
                imageDraft = prepared
            } catch {
                shakeTrigger += 1
            }
        }
    }

    private func preparePicked(image: NSImage) {
        Task {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try self.pipeline.prepare(image: image)
                }.value
                imageDraft = prepared
            } catch {
                shakeTrigger += 1
            }
        }
    }
}

/// Reaches into the host window and calls `unregisterDraggedTypes()`
/// on every `NSTextField` in the tree. This is the only way to keep
/// the composer's text field from intercepting file drops as text:
/// AppKit dispatches drags deepest-first to any view that's
/// `registeredForDraggedTypes`, and `NSTextField` natively claims
/// `.fileURL` / `.string`. Once unregistered, drag events bubble up
/// to the SwiftUI `.onDrop` modifier on `ChatView`.
///
/// Idempotent — calling `unregisterDraggedTypes()` twice is a no-op.
/// The sweep is guarded by window identity so it only re-runs when
/// the view moves to a different window (e.g. after window restore),
/// not on every SwiftUI body re-evaluation.
private struct DisableTextFieldDrops: NSViewRepresentable {
    func makeNSView(context: Context) -> Hook { Hook() }

    func updateNSView(_ nsView: Hook, context: Context) {
        nsView.scheduleSweepIfNeeded()
    }

    final class Hook: NSView {
        private weak var lastSweptWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleSweep()
        }

        func scheduleSweepIfNeeded() {
            guard window !== lastSweptWindow else { return }
            scheduleSweep()
        }

        func scheduleSweep() {
            lastSweptWindow = window
            DispatchQueue.main.async { [weak self] in self?.sweep() }
        }

        private func sweep() {
            guard let root = window?.contentView else { return }
            walk(root)
        }

        private func walk(_ view: NSView) {
            if view is NSTextField {
                view.unregisterDraggedTypes()
            }
            for sub in view.subviews { walk(sub) }
        }
    }
}

/// One precomputed row's worth of view-state. Lives outside ForEach
/// so each render walks the messages array once instead of N times.
/// Keyed by `persistentModelID` so an in-place id update on a
/// pending row doesn't change the view's identity.
private struct RowItem: Identifiable {
    let message: CachedMessage
    let isMine: Bool
    let isNewGroup: Bool
    var isLastInGroup: Bool
    let replyTarget: CachedMessage?
    let reactions: MessageReactions
    let mentionResolutions: [MentionMatch]
    var separatorDate: Date?
    var id: PersistentIdentifier { message.persistentModelID }
}

/// Equatable key for the messages-driven change detector. Holding two
/// O(1) scalars lets `.onChange(of:)` short-circuit without walking the
/// full `messages` array — `messages.reduce(...)` re-runs every body
/// pass, which is ~40×/sec during scroll.
private struct MessagesChangeKey: Equatable {
    let count: Int
    let lastID: Int?
}

/// Programmatic scroll request for operations outside the ScrollViewReader
/// scope (scene resume, jump-to-latest pill, reply-chip jump). Set on
/// `externalScroll` state; consumed by the onChange inside the reader.
private struct ExternalScrollRequest: Equatable {
    let id: PersistentIdentifier
    let anchor: UnitPoint
    let animated: Bool
}

/// Threshold derived from one geometry tick: within 100pt of the
/// top of the content. Triggers history pagination via
/// `handleScrollEdgeState`. (The bottom-edge signal lives in
/// `currentBottomGap`, read at end-of-gesture rather than projected
/// through this struct — see `scrollEdgeState`.)
private struct ScrollEdgeState: Equatable {
    let nearTop: Bool
}

/// Toolbar pill that appears on the right when Sparkle reports a new
/// version. Tapping triggers the standard Sparkle update sheet.
private struct UpdateAvailablePill: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .imageScale(.medium)
                Text("Update available")
                    .font(.subheadline)
                    .fontWeight(.light)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Color.accentColor, in: .capsule)
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: Color.accentColor.opacity(0.25), radius: 4, y: 1)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}

/// Floating "↓ N new" chip that appears near the bottom edge of the
/// message list when new bubbles arrive while the user is reading
/// scrollback. Tapping fires the `action` closure (the parent jumps
/// the scroll to the latest bubble). Glass styling keeps it visually
/// continuous with the rest of the chrome on macOS 26+;
/// `adaptiveGlassProminent` falls back to bordered-prominent on 15.
private struct JumpToLatestPill: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .imageScale(.medium)
                Text("\(count) \(count == 1 ? "new message" : "new messages")")
                    .font(.subheadline)
                    .fontWeight(.light)
                    .monospacedDigit()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Color.accentColor, in: .capsule)
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: Color.accentColor.opacity(0.25), radius: 4, y: 1)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}

/// Centered date pill shown between message groups that fall on
/// different calendar days. Matches iMessage's floating date pill.
private struct DateSeparatorView: View {
    let date: Date

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(.fill.quaternary, in: Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }

    private var label: String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let days = cal.dateComponents([.day], from: date, to: .now).day ?? 0
        if days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}


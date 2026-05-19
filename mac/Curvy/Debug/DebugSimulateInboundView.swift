#if DEBUG
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Debug-only window that posts an arbitrary encrypted message to the
/// debug room (Issue #2) *as* one of the hardcoded debug peers
/// (Alice/Bob/Carol), without changing our own identity. The next poll
/// tick decrypts + ingests it through the production pipeline, so the
/// resulting bubble exercises every render path that a real inbound
/// message would.
///
/// Scope: always targets the main room poller. DM simulation would need
/// the chosen peer to have previously announced identity (so a DM
/// poller exists) — straightforward to add later by surfacing a
/// conversation picker here.
struct DebugSimulateInboundView: View {
    static let windowID = "debug-simulate-inbound"

    @Environment(MessageStore.self) private var messages

    @State private var persona: Persona = DebugPersonas.all[0]
    @State private var kind: Kind = .text

    @State private var bodyText: String = ""
    @State private var replyToID: String = ""

    @State private var emoji: String = "👋"
    @State private var targetID: String = ""

    @State private var pickedImage: PickedImage?
    @State private var caption: String = ""
    @State private var showingFileImporter = false

    @State private var sending = false
    @State private var errorText: String?
    @State private var justSent = false

    @FocusState private var focusedField: Field?

    enum Field: Hashable { case body, emoji, target, caption, replyTo }

    enum Kind: String, CaseIterable, Identifiable {
        case text, reaction, image
        var id: String { rawValue }
        var label: String {
            switch self {
            case .text: "Text"
            case .reaction: "Reaction"
            case .image: "Image"
            }
        }
        var symbol: String {
            switch self {
            case .text: "text.bubble"
            case .reaction: "face.smiling"
            case .image: "photo"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(selection: $persona) {
                        ForEach(DebugPersonas.all) { p in
                            Text(p.displayName).tag(p)
                        }
                    } label: {
                        Label("From", systemImage: "person.crop.circle")
                    }

                    Picker(selection: $kind) {
                        ForEach(Kind.allCases) { k in
                            Label(k.label, systemImage: k.symbol).tag(k)
                        }
                    } label: {
                        Label("Type", systemImage: "square.grid.2x2")
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    switch kind {
                    case .text:
                        textFields
                    case .reaction:
                        reactionFields
                    case .image:
                        imageFields
                    }
                } header: {
                    Text(kindHeader)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            footer
        }
        .frame(width: 480)
        .navigationTitle("Simulate Inbound")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    guard canSend, !sending else { return }
                    Task { await send() }
                } label: {
                    if sending {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .colorScheme(.dark)
                            Text("Sending…")
                        }
                        .foregroundStyle(.white)
                    } else {
                        Text("Send")
                            .foregroundStyle(.white)
                    }
                }
                .keyboardShortcut(.return)
                .adaptiveGlassProminent()
                .tint(Color.curvyInk)
            }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            handleFileImport(result)
        }
        .onChange(of: kind) { _, _ in focusPrimaryField() }
        .onAppear { focusPrimaryField() }
    }

    private var kindHeader: String {
        switch kind {
        case .text: "Message"
        case .reaction: "Reaction"
        case .image: "Image"
        }
    }

    @ViewBuilder private var textFields: some View {
        TextField("Body", text: $bodyText, prompt: Text("What should they say?"), axis: .vertical)
            .lineLimit(2...8)
            .focused($focusedField, equals: .body)
        replyToField
    }

    @ViewBuilder private var reactionFields: some View {
        TextField("Emoji", text: $emoji)
            .focused($focusedField, equals: .emoji)
        TextField("Target", text: $targetID, prompt: Text("Comment ID"))
            .focused($focusedField, equals: .target)
    }

    @ViewBuilder private var imageFields: some View {
        imagePickerRow
        TextField("Caption", text: $caption, prompt: Text("Optional"), axis: .vertical)
            .lineLimit(1...4)
            .focused($focusedField, equals: .caption)
        replyToField
    }

    @ViewBuilder private var imagePickerRow: some View {
        if let picked = pickedImage, let preview = picked.thumbnail {
            HStack(spacing: 12) {
                Image(nsImage: preview)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.separator, lineWidth: 0.5)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(picked.url.lastPathComponent)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(picked.prepared.width) × \(picked.prepared.height) · \(formatBytes(picked.prepared.bytes.count))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                Button("Replace") { showingFileImporter = true }
                    .buttonStyle(.borderless)
                Button(role: .destructive) {
                    pickedImage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
        } else {
            Button {
                showingFileImporter = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.plus")
                    Text("Choose Image…")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder private var replyToField: some View {
        TextField("Reply to", text: $replyToID, prompt: Text("Comment ID · optional"))
            .focused($focusedField, equals: .replyTo)
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 6) {
            if let errorText {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(errorText)
                    .foregroundStyle(.red)
            } else if justSent {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Sent — watch for it on the next poll tick.")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text("Posts to the main room. Use **Copy ID** on a message to grab its ID.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var canSend: Bool {
        guard messages.roomPoller != nil else { return false }
        switch kind {
        case .text:
            return !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .reaction:
            return !emoji.isEmpty && Int(targetID) != nil
        case .image:
            return pickedImage != nil
        }
    }

    private func focusPrimaryField() {
        switch kind {
        case .text: focusedField = .body
        case .reaction: focusedField = .target
        case .image: focusedField = pickedImage == nil ? nil : .caption
        }
    }

    private func send() async {
        guard let poller = messages.roomPoller else {
            errorText = "Main room poller isn't running."
            return
        }
        errorText = nil
        justSent = false
        sending = true
        defer { sending = false }

        do {
            let payload = try await buildPayload(poller: poller)
            try await poller.debugPostInbound(payload)
            resetFields()
            justSent = true
        } catch {
            errorText = "couldn't post — \(error.localizedDescription)"
        }
    }

    private func buildPayload(poller: ConversationPoller) async throws -> MessagePayload {
        let now = Date()
        let sender = persona.displayName
        let trimmedReply = replyToID.trimmingCharacters(in: .whitespacesAndNewlines)
        let replyToOrNil: String? = trimmedReply.isEmpty ? nil : trimmedReply

        switch kind {
        case .text:
            return .text(TextMessage(
                sender: sender,
                body: bodyText,
                replyTo: replyToOrNil,
                mentions: nil,
                sentAt: now
            ))
        case .reaction:
            return .reaction(ReactionMessage(
                sender: sender,
                targetID: targetID,
                emoji: emoji,
                sentAt: now
            ))
        case .image:
            guard let picked = pickedImage else {
                throw NSError(domain: "DebugSimulateInbound", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "no image selected"
                ])
            }
            let blob = try await poller.debugUploadInboundBlob(prepared: picked.prepared)
            let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
            return .image(ImageMessage(
                sender: sender,
                assetPath: blob.assetPath,
                assetSha: blob.assetSha,
                mime: blob.mime,
                keyB64: blob.keyB64,
                nonceB64: blob.nonceB64,
                size: blob.size,
                width: blob.width,
                height: blob.height,
                caption: trimmedCaption.isEmpty ? nil : trimmedCaption,
                replyTo: replyToOrNil,
                sentAt: now
            ))
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorText = "couldn't open file — \(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            do {
                let prepared = try ImagePipeline().prepare(url: url)
                pickedImage = PickedImage(url: url, prepared: prepared)
                errorText = nil
                focusedField = .caption
            } catch {
                errorText = "couldn't read image — \(error.localizedDescription)"
            }
        }
    }

    private func resetFields() {
        bodyText = ""
        replyToID = ""
        targetID = ""
        caption = ""
        pickedImage = nil
    }

    private func formatBytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

private struct PickedImage: Equatable {
    let url: URL
    let prepared: ImagePipeline.Prepared

    var thumbnail: NSImage? { NSImage(data: prepared.bytes) }
}
#endif


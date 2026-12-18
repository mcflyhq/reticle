import AppKit
import ReticleCore
import SwiftUI

struct ReviewPane: View {
    let model: FeedbackReview
    let reload: () -> Void
    let copyPreview: () -> Void
    let sendReply: () -> Void
    let copyDraft: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if model.sessions.isEmpty {
                if model.loading {
                    ProgressView("Reading saved pins…")
                } else {
                    ContentUnavailableView {
                        Label(model.notice == nil ? "No saved pins" : "Can’t open feedback",
                              systemImage: model.notice == nil ? "pin" : "exclamationmark.triangle")
                    } description: {
                        Text(model.notice ?? "Choose Annotate in the Reticle menu, then add a pin to review it here.")
                    } actions: {
                        Button("Reload", systemImage: "arrow.clockwise", action: reload)
                            .help("Reload saved feedback (⌘R)")
                    }
                }
            } else {
                if let notice = model.notice {
                    HStack {
                        Label(notice, systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Reload", action: reload).disabled(model.loading)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(.orange.opacity(0.10))
                }
                HSplitView {
                    PinSidebar(model: model, reload: reload)
                        .frame(minWidth: 228, idealWidth: 274, maxWidth: 380)
                        .disabled(model.reply != nil)
                        .accessibilityHidden(model.reply != nil)
                    Group {
                        if model.pins.isEmpty {
                            ContentUnavailableView("Select pins to copy", systemImage: "checklist",
                                                   description: Text("Choose a pin or select All Pins in the sidebar."))
                        } else if model.conversations.isEmpty {
                            ClipboardPreview(model: model, copyPreview: copyPreview)
                        } else {
                            VSplitView {
                                ClipboardPreview(model: model, copyPreview: copyPreview)
                                    .frame(minHeight: model.hasShortNote ? 174 : 244, idealHeight: 304)
                                    .layoutPriority(model.format == .markdown ? 1 : 0)
                                Conversations(model: model)
                                    .frame(minHeight: model.notice == nil ? 164 : 132, idealHeight: 218)
                                    .layoutPriority(model.hasShortNote ? 1 : 0)
                            }
                        }
                    }
                    .frame(minWidth: 424, maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                    .disabled(model.reply != nil || model.imagePreview != nil)
                    .accessibilityHidden(model.reply != nil || model.imagePreview != nil)
                    .overlay {
                        if let reply = model.reply {
                            ReplyComposer(reply: reply, send: sendReply, cancel: model.cancelReply,
                                          discard: model.discardReply, copyDraft: copyDraft)
                        } else if let state = model.imagePreview, let request = model.imageRequest {
                            PinImagePreview(model: model, pin: request.pin, state: state,
                                            reload: reload, copyPreview: copyPreview)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.113, green: 0.117, blue: 0.13))
        .disabled(model.find != nil)
        .accessibilityHidden(model.find != nil)
        .overlay {
            if let find = model.find {
                SavedPinSearchPane(search: find, open: { model.open($0, in: find) }, cancel: model.endFind)
            }
        }
    }
}

#if DEBUG
#Preview("Reply to a pin") {
    @Previewable @State var review = FeedbackReviewController.sampleReview(state: "reply")
    ReviewPane(
        model: review,
        reload: { review = FeedbackReviewController.sampleReview(state: "reply") },
        copyPreview: {},
        sendReply: {
            guard let reply = review.reply, reply.canSend else { return }
            review = FeedbackReviewController.sampleReview(state: "answered", answer: reply.text)
        },
        copyDraft: {}
    )
    .frame(width: ReviewWindow.standard.width, height: ReviewWindow.standard.height)
    .preferredColorScheme(.dark)
}
#endif

private struct PinSidebar: View {
    let model: FeedbackReview
    let reload: () -> Void
    @Environment(\.controlActiveState) private var activation
    @FocusState private var focused: Bool

    private var shouldFocusPins: Bool {
        activation == .key && model.find == nil && model.reply == nil && model.imagePreview == nil
    }

    private func name(for session: AnnotationSession) -> String {
        let prefix = session.surface.appName + " · "
        return session.title.hasPrefix(prefix) ? String(session.title.dropFirst(prefix.count)) : session.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let session = model.session {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(model.sessions) { item in
                            Button { model.chooseSession(item.id) } label: {
                                let timestamp = item.createdAt.formatted(date: .abbreviated, time: .standard)
                                Label("\(item.title)  ·  \(timestamp)",
                                      systemImage: item.id == session.id ? "checkmark" : "clock")
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(verbatim: name(for: session))
                                    .font(.system(size: 16, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 4) {
                                if name(for: session) != session.surface.appName {
                                    Text(verbatim: session.surface.appName).lineLimit(1)
                                    Text("·")
                                }
                                ReviewTimestamp(date: session.createdAt).fixedSize()
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.74))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose session, \(session.title)")
                    .help("Choose a saved session. ⌘[ for older, ⌘] for newer.")
                    Button("Reload feedback", systemImage: "arrow.clockwise", action: reload)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(model.loading)
                        .help("Reload saved feedback (⌘R)")
                }
                .padding(.horizontal, 18)
                .frame(height: 66)
                Button(action: model.beginFind) {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass")
                        Text("Find saved pins")
                        Spacer()
                        Text("⌘F").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 27)
                    .background(.white.opacity(0.065), in: .rect(cornerRadius: 7))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.78))
                .padding(.horizontal, 12)
                .disabled(!model.canFind)
                .accessibilityLabel("Find saved pins")
                .help("Find a pin in any saved session (⌘F)")
                ScrollViewReader { reader in
                    pinList(session)
                        .task(id: model.openedPin) {
                            guard let id = model.openedPin, model.selection == [.pin(id)] else { return }
                            // A new List initially estimates variable row
                            // heights. Recenter after the first layout pass.
                            reader.scrollTo(id, anchor: .center)
                            await Task.yield()
                            guard !Task.isCancelled, model.selection == [.pin(id)] else { return }
                            reader.scrollTo(id, anchor: .center)
                        }
                }
                if let request = model.imageRequest {
                    let title = model.imagePreview == nil ? "Preview image" : "Hide image"
                    Button { model.toggleImage(request) } label: {
                        HStack(spacing: 7) {
                            Label(title, systemImage: "photo")
                            Spacer()
                            Text("Space").foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 27)
                        .background(.white.opacity(0.065), in: .rect(cornerRadius: 7))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(.horizontal, 12)
                    .frame(height: 42)
                    .accessibilityLabel("\(title) for pin \(request.pin.pinNumber)")
                    .help("\(title) for pin \(request.pin.pinNumber) (Space)")
                } else {
                    Label("⌘-click to select multiple pins", systemImage: "cursorarrow")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                }
            }
        }
        .background(Color(red: 0.145, green: 0.15, blue: 0.167))
    }

    private func pinList(_ session: AnnotationSession) -> some View {
        List(selection: Binding(get: { model.selection }, set: { model.select($0) })) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack").frame(width: 22)
                Text("All Pins").fontWeight(.medium)
                Spacer()
                Text(session.annotations.count, format: .number).monospacedDigit()
            }
            .padding(.vertical, 7)
            .foregroundStyle(.white.opacity(0.94))
            .tag(FeedbackReview.Row.all)
            .help("Select all pins (⌘A)")
            ForEach(session.annotations) { pin in
                PinRow(pin: pin)
                    .tag(FeedbackReview.Row.pin(pin.id))
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .focused($focused)
        .onChange(of: shouldFocusPins, initial: true) {
            if shouldFocusPins { focused = true }
        }
        .id(session.id)
    }
}

private struct SavedPinSearchPane: View {
    let search: SavedPinSearch
    let open: (SavedPinSearch.Hit) -> Void
    let cancel: () -> Void
    @Environment(\.controlActiveState) private var activation
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find an app, note, control or reply", text: Binding(get: { search.query }, set: search.update))
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .onChange(of: activation, initial: true) {
                        if activation == .key { focused = true }
                    }
                    .onChange(of: search.focusRequest) { focused = true }
                    .onSubmit { search.submit(open) }
                    .accessibilityLabel("Find saved pins")
                if !search.query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") {
                        search.update("")
                        focused = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear search (Esc)")
                }
                Button("Cancel", action: cancel).font(.body)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 20)
            .frame(height: 56)
            Divider()
            if search.searching {
                ProgressView("Finding pins…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if search.hits.isEmpty {
                ContentUnavailableView("No matching pins", systemImage: "magnifyingglass",
                                       description: Text("Try a different app, note, control or reply."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
            Divider()
            HStack(spacing: 14) {
                if search.searching {
                    Text("Searching saved pins")
                } else if search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Recent pins")
                } else {
                    Text(search.hits.count == 1 ? "1 matching pin" : "\(search.hits.count) matching pins")
                }
                Spacer()
                if !search.hits.isEmpty {
                    Text("↑↓  Navigate")
                    Text("↩  Open pin")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .frame(height: 39)
        }
        .background(Color(red: 0.113, green: 0.117, blue: 0.13))
    }

    private var results: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(search.hits) { hit in
                        let session = search.sessions[hit.id.session]
                        let selected = search.current?.id == hit.id
                        Button { open(hit) } label: {
                            SearchResult(hit: hit, pin: session.annotations[hit.id.pin], session: session)
                        }
                        .buttonStyle(.plain)
                        .background(.white.opacity(selected ? 0.12 : 0), in: .rect(cornerRadius: 8))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(10)
            }
            .id(search.query)
            .onChange(of: search.cursor) {
                if let hit = search.current { reader.scrollTo(hit.id) }
            }
        }
    }
}

private struct SearchResult: View {
    let hit: SavedPinSearch.Hit
    let pin: Annotation
    let session: AnnotationSession
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 12) {
            PinNumber(number: pin.pinNumber)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if hit.field == .note {
                        Text(hit.excerpt)
                    } else {
                        Text(verbatim: SavedPinSearch.Hit.line(pin.comment.prefix(100)))
                    }
                    Spacer(minLength: 8)
                    ReviewTimestamp(date: session.createdAt).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
                HStack(spacing: 7) {
                    if hit.field == .session {
                        Text(hit.excerpt)
                    } else {
                        Text(verbatim: session.reviewTitle)
                            .truncationMode(.middle)
                            .frame(maxWidth: hit.field == .note ? nil : 200, alignment: .leading)
                            .fixedSize(horizontal: hit.field != .note, vertical: false)
                    }
                    if hit.field != .note && hit.field != .session {
                        Text("·")
                        Text(verbatim: hit.field.rawValue).fontWeight(.medium).fixedSize()
                        Text(hit.excerpt).foregroundStyle(.white.opacity(0.84))
                    }
                }
                .font(.callout)
                .foregroundStyle(.white.opacity(0.68))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 11)
        .frame(height: 56)
        .contentShape(.rect)
        .background(.white.opacity(hovered ? 0.06 : 0), in: .rect(cornerRadius: 8))
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
    }
}

private struct ReviewTimestamp: View {
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale
    let date: Date

    var body: some View {
        Text(verbatim: date.formatted(Date.FormatStyle(locale: locale, timeZone: timeZone)
            .month(.abbreviated).day().hour().minute()))
    }
}

private struct PinNumber: View {
    let number: Int

    var body: some View {
        Text(verbatim: String(number))
            .font(.caption.weight(.bold))
            .monospacedDigit()
            .padding(.horizontal, 3)
            .frame(minWidth: 22, minHeight: 22)
            .foregroundStyle(.white)
            .background { Capsule(style: .circular).fill(Color(red: 0.045, green: 0.39, blue: 0.86)) }
            .accessibilityLabel("Pin \(number)")
    }
}

private struct PinRow: View {
    let pin: Annotation

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            PinNumber(number: pin.pinNumber)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: pin.comment)
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .padding(.top, 2)
                HStack(spacing: 5) {
                    switch pin.status {
                    case .resolved:
                        Label("Resolved", systemImage: "checkmark.circle")
                    case .acknowledged where pin.openQuestion != nil, .pending where pin.openQuestion != nil:
                        Label("Needs reply", systemImage: "questionmark.circle")
                    case .acknowledged:
                        Label("Acknowledged", systemImage: "eye")
                    case .pending:
                        Label("Pending", systemImage: "clock")
                    case .dismissed:
                        EmptyView()
                    }
                    Spacer(minLength: 0)
                    if !pin.thread.isEmpty {
                        Image(systemName: "bubble.left")
                        Text(pin.thread.count, format: .number)
                            .accessibilityLabel(pin.thread.count == 1 ? "1 reply" : "\(pin.thread.count) replies")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct PinImagePreview: View {
    let model: FeedbackReview
    let pin: Annotation
    let state: FeedbackImage.State
    let reload: () -> Void
    let copyPreview: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("Saved image")
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if case .ready(let image) = state {
                    Text(verbatim: "\(image.width) × \(image.height) px")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done", action: model.closeImage)
                    .accessibilityLabel("Close image preview")
                    .help("Close image preview (Esc)")
            }
            Group {
                switch state {
                case .loading:
                    ProgressView("Opening image…")
                case .unavailable:
                    VStack(spacing: 8) {
                        Image(systemName: "photo").font(.title)
                        Text("Image unavailable").font(.headline)
                        Button("Reload feedback", systemImage: "arrow.clockwise", action: reload)
                            .help("Reload saved feedback (⌘R)")
                    }
                    .multilineTextAlignment(.center)
                case .ready(let image):
                    Image(image.thumbnail, scale: 1, label: Text("Saved crop for pin \(pin.pinNumber)"))
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: CGFloat(image.thumbnail.width), maxHeight: CGFloat(image.thumbnail.height))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.28), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.12)) }
            HStack(alignment: .top, spacing: 10) {
                PinNumber(number: pin.pinNumber)
                Text(verbatim: pin.comment)
                    .lineLimit(4)
                    .padding(.top, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if model.copyResult == .failed {
                    Label("Copy failed. Try again.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    Text(model.format == .notes ? "Copies the pin number and note." : "Copies text including local image paths.")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                CopyTextButton(model: model, title: model.format == .notes ? "Copy note" : "Copy Markdown",
                               copyPreview: copyPreview)
            }
            .font(.callout)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.113, green: 0.117, blue: 0.13))
    }
}

private struct ClipboardPreview: View {
    let model: FeedbackReview
    let copyPreview: () -> Void
    @State private var jumpTo: Destination?

    private enum Destination { case header, pins }

    var body: some View {
        ScrollViewReader { reader in
            content(reader: reader)
        }
    }

    private func content(reader: ScrollViewProxy) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text("Clipboard Preview")
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                if model.format == .markdown, let jumpTo {
                    let title = jumpTo == .pins ? "Jump to pins" : "Show header"
                    let icon = jumpTo == .pins ? "arrow.down.to.line" : "arrow.up.to.line"
                    Button { reader.scrollTo(jumpTo, anchor: .top) } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(title, systemImage: icon)
                            Text(title)
                            Image(systemName: icon)
                        }
                    }
                    .font(.callout)
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color(red: 0.60, green: 0.78, blue: 1))
                    .accessibilityLabel(title)
                    .help(title)
                }
                Spacer()
                Picker("Copy format", selection: Binding(get: { model.format }, set: { model.chooseFormat($0) })) {
                    ForEach(FeedbackReview.Format.allCases, id: \.self) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Notes Only (⌘1) or Markdown (⌘2)")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if model.format == .markdown, let marker = model.preview.range(of: "\n### #") {
                        // Replace just the line break with a scroll target.
                        // Copy always uses the unaltered export.
                        let split = marker.lowerBound
                        Text(verbatim: String(model.preview[..<split]))
                            .id(Destination.header)
                        Text(verbatim: String(model.preview[model.preview.index(after: split)...]))
                            .id(Destination.pins)
                            .onGeometryChange(for: Destination?.self) { geometry in
                                guard let visible = geometry.bounds(of: .scrollView) else { return nil }
                                if visible.maxY < 20 { return .pins }
                                return visible.minY >= -14 ? .header : nil
                            } action: { jumpTo = $0 }
                    } else {
                        Text(verbatim: model.preview)
                    }
                }
                .font(model.format == .notes ? .body : .system(.callout, design: .monospaced))
                .lineSpacing(model.format == .markdown ? 1 : 2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .id(model.preview)
            .background(Color.black.opacity(0.28), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.12)) }
            .accessibilityLabel("Text to copy")
            HStack(spacing: 10) {
                if model.copyResult == .failed {
                    Label("Copy failed. Try again.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if model.format == .notes {
                    Label("Pin numbers and notes only", systemImage: "text.alignleft")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Includes app details, replies and any local image paths.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                CopyTextButton(model: model, title: model.copyTitle, copyPreview: copyPreview)
            }
            .font(.callout)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

private struct CopyTextButton: View {
    let model: FeedbackReview
    let title: String
    let copyPreview: () -> Void

    var body: some View {
        Button(action: copyPreview) {
            HStack(spacing: 6) {
                Image(systemName: model.copyResult == .copied ? "checkmark" : "doc.on.doc")
                Text(model.copyResult == .copied ? "Copied" : title)
                    .fontWeight(.medium)
                Text("⌘C").opacity(0.8)
            }
            .frame(minWidth: 114, minHeight: 30)
            .padding(.horizontal, 10)
            .fixedSize()
        }
        .buttonStyle(CopyPreviewStyle())
        .disabled(!model.canCopy)
        .help("Copy feedback as plain text (⌘C)")
        .accessibilityLabel(model.copyResult == .copied ? "Copied" : title)
    }
}

struct CopyPreviewStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(Color(red: 0.045, green: 0.39, blue: 0.86), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.16)) }
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(enabled ? 1 : 0.45)
            .contentShape(.rect(cornerRadius: 8))
    }
}

private struct Conversations: View {
    let model: FeedbackReview

    var body: some View {
        let pins = model.conversations
        let questions = pins.filter { $0.openQuestion != nil }
        let target = model.savedReply ?? questions.first.flatMap { pin in
            pin.thread.last.map { FeedbackReview.MessageID(pin: pin.id, message: $0.id) }
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Replies").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let saved = model.savedReply, let pin = pins.first(where: { $0.id == saved.pin }) {
                    Label("Saved to pin \(pin.pinNumber)", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                }
                Spacer()
                Text(model.format == .markdown ? "Included in Markdown" : "Excluded from copy")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(pins) { pin in
                            let question = pin.openQuestion
                            ForEach(pin.thread) { message in
                                let actionable = message.id == question?.id
                                HStack(alignment: .top, spacing: 11) {
                                    Reply(number: pin.pinNumber, author: message.author, date: message.createdAt,
                                          text: message.body, needsReply: actionable)
                                    if actionable {
                                        Button { model.beginReply(to: pin) } label: {
                                            HStack(spacing: 5) {
                                                Image(systemName: "arrowshape.turn.up.left")
                                                Text("Reply").fontWeight(.medium)
                                                if questions.count == 1 { Text("⌘↩").opacity(0.8) }
                                            }
                                            .fixedSize()
                                            .font(.callout)
                                            .padding(.horizontal, 9)
                                            .frame(height: 25)
                                            .background(.white.opacity(0.085), in: .rect(cornerRadius: 7))
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(!model.canReply)
                                        .accessibilityLabel("Reply to the agent on pin \(pin.pinNumber)")
                                        .help("Reply to the question on pin \(pin.pinNumber)")
                                    }
                                }
                                .id(FeedbackReview.MessageID(pin: pin.id, message: message.id))
                            }
                            if let summary = pin.resolutionSummary, !summary.isEmpty,
                               pin.thread.last?.body != summary {
                                Reply(number: pin.pinNumber, author: "Resolution", date: pin.updatedAt,
                                      text: summary, needsReply: false)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
                .id(pins.map(\.id))
                .task(id: target) {
                    if let target { reader.scrollTo(target) }
                }
            }
        }
    }
}

private struct Reply: View {
    let number: Int?
    let author: String
    let date: Date
    let text: String
    let needsReply: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            if let number { PinNumber(number: number) }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(verbatim: author == "agent" ? "Agent" : (author == "user" ? "You" : author)).fontWeight(.medium)
                        .lineLimit(1)
                    ReviewTimestamp(date: date)
                        .font(.caption).foregroundStyle(.secondary)
                    if needsReply {
                        Text("Question").font(.caption.weight(.medium)).foregroundStyle(.orange)
                    }
                }
                .padding(.top, 2)
                Text(verbatim: text).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ReplyComposer: View {
    let reply: QuestionReply
    let send: () -> Void
    let cancel: () -> Void
    let discard: () -> Void
    let copyDraft: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                PinNumber(number: reply.pin.pinNumber)
                Text("Reply to agent")
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        Reply(number: nil, author: "Your note", date: reply.pin.createdAt,
                              text: reply.pin.comment, needsReply: false)
                        ForEach(reply.pin.thread) { message in
                            Reply(number: nil, author: message.author, date: message.createdAt,
                                  text: message.body, needsReply: message.id == reply.question.id)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                }
                .padding(.bottom, 16)
                .onAppear { reader.scrollTo(reply.question.id, anchor: .top) }
            }
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: Binding(get: { reply.text }, set: {
                    if !reply.sending && !reply.confirmingDiscard { reply.text = $0 }
                }))
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .overlay(alignment: .topLeading) {
                        if reply.text.isEmpty {
                            Text("Write a reply…").foregroundStyle(.secondary)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(10)
                    .frame(minHeight: 88, idealHeight: 122, maxHeight: 145)
                    .background(.black.opacity(0.28), in: .rect(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(focused ? Color.accentColor : .white.opacity(0.15), lineWidth: focused ? 1.5 : 1)
                    }
                    .disabled(reply.sending || reply.confirmingDiscard)
                    .accessibilityLabel("Reply to the agent on pin \(reply.pin.pinNumber)")
                    .onAppear { focused = true }
                    .onChange(of: reply.sending || reply.confirmingDiscard) {
                        if !reply.sending && !reply.confirmingDiscard { focused = true }
                    }
                if reply.confirmingDiscard {
                    HStack {
                        Text("Discard your reply?")
                        Spacer()
                        Button("Keep Writing", action: cancel)
                        Button("Discard Reply", role: .destructive, action: discard)
                    }
                    .frame(height: 30)
                } else {
                    if let failure = reply.failure {
                        Label(failure.rawValue, systemImage: "exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(.orange)
                    }
                    HStack(spacing: 14) {
                        if reply.copyResult == .failed {
                            Text("Copy failed. Try again.").foregroundStyle(.orange)
                        } else if reply.failure != .stale {
                            Text("Return for a new line").foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button("Cancel", action: cancel)
                            .buttonStyle(.plain)
                            .help("Cancel reply (Esc)")
                            .disabled(reply.sending)
                        if reply.failure == .stale {
                            Button(action: copyDraft) {
                                Label(reply.copyResult == .copied ? "Copied" : "Copy Draft",
                                      systemImage: reply.copyResult == .copied ? "checkmark" : "doc.on.doc")
                                    .frame(minWidth: 110, minHeight: 30)
                            }
                            .buttonStyle(CopyPreviewStyle())
                            .disabled(reply.text.isEmpty)
                        } else {
                            Button(action: send) {
                                HStack(spacing: 7) {
                                    Text(reply.sending ? "Sending…" : "Send").fontWeight(.medium)
                                    if !reply.sending { Text("⌘↩").opacity(0.8) }
                                }
                                .frame(minWidth: 96, minHeight: 30)
                            }
                            .buttonStyle(CopyPreviewStyle())
                            .disabled(!reply.canSend)
                            .accessibilityLabel("Send reply")
                            .help("Send reply (⌘Return)")
                        }
                    }
                }
            }
            .font(.callout)
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.113, green: 0.117, blue: 0.13))
    }
}

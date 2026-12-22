#if canImport(SwiftUI)
import SwiftUI
import UIKit

struct CodexView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let peerID: String
    @State private var path: [String] = []

    private var sessions: CodexSessions { model.codex }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !sessions.online {
                    CodexNotice(peerID: peerID)
                }
                if let issue = sessions.issue, path.isEmpty {
                    Text(fromCore(issue)).foregroundStyle(.secondary)
                }
                section("Loaded", threads: sessions.threads.filter(\.loaded))
                section("Recent", threads: sessions.threads.filter { !$0.loaded })
            }
            .listStyle(.plain)
            .overlay {
                if sessions.threads.isEmpty && sessions.online && sessions.issue == nil {
                    if sessions.listing {
                        ProgressView()
                    } else {
                        ContentUnavailableView("No sessions yet", systemImage: "bubble.left",
                            description: Text("Start a conversation in Codex on your computer."))
                    }
                }
            }
            .refreshable { await sessions.reload() }
            .navigationTitle("Codex")
            .toolbar {
                Button("Done") { dismiss() }
            }
            .navigationDestination(for: String.self) { _ in
                CodexChatView(peerID: peerID)
            }
            .onChange(of: path) { _, path in
                if path.isEmpty {
                    sessions.close()
                    sessions.refresh()
                }
            }
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, threads: [CodexConversation]) -> some View {
        if !threads.isEmpty {
            Section(title) {
                ForEach(threads) { thread in
                    Button {
                        sessions.open(thread)
                        path = [thread.id]
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: thread.title.isEmpty ? String(localized: "Untitled") : thread.title)
                                .font(.body.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            HStack(spacing: 8) {
                                if thread.loaded { CodexStateLabel(thread: thread) }
                                Text(verbatim: thread.project).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(Date(timeIntervalSince1970: TimeInterval(thread.updatedAt)), style: .relative)
                                    .lineLimit(1).layoutPriority(1)
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!sessions.online)
                }
            }
        }
    }
}

private struct CodexStateLabel: View {
    let thread: CodexConversation

    private var label: LocalizedStringKey {
        switch thread.state {
        case "approval": "Awaiting approval"
        case "question": "Awaiting input"
        case "active": "Working"
        case "idle": thread.writable ? "Ready" : "Read only"
        default: "Unavailable"
        }
    }

    private var symbol: String {
        switch thread.state {
        case "approval": "lock"
        case "question": "questionmark.bubble"
        case "active": "waveform"
        case "idle": "checkmark.circle"
        default: "exclamationmark.circle"
        }
    }

    var body: some View {
        Label(label, systemImage: symbol)
            .foregroundStyle(thread.state == "active" ? Color.accentColor :
                            thread.state == "idle" ? Color.secondary : .orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CodexNotice: View {
    @Environment(AppModel.self) private var model
    let peerID: String

    var body: some View {
        if !model.catalog[peerID].canCodex {
            Text("Waiting for the computer…").foregroundStyle(.secondary)
        } else if model.codex.connecting {
            ProgressView("Connecting to Codex…")
        } else {
            HStack {
                Text("Can’t reach Codex. Check the daemon on your computer.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { model.codex.retry() }.buttonStyle(.borderless)
            }
        }
    }
}

private struct CodexChatView: View {
    @Environment(AppModel.self) private var model
    let peerID: String
    @State private var following = true
    @State private var loadingAnchor: String?
    @FocusState private var editing: Bool

    private var sessions: CodexSessions { model.codex }

    var body: some View {
        VStack(spacing: 0) {
            if !sessions.online {
                CodexNotice(peerID: peerID).padding()
            }
            if let issue = sessions.issue {
                HStack {
                    Text(fromCore(issue)).font(.callout)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark.circle.fill") { sessions.issue = nil }
                        .labelStyle(.iconOnly)
                }
                .foregroundStyle(.secondary)
                .padding()
            }
            if !sessions.loadedPage {
                Spacer()
                if sessions.reading {
                    ProgressView("Opening session…")
                } else if sessions.online {
                    Button("Retry") { sessions.read() }.buttonStyle(.bordered)
                }
                Spacer()
            } else {
                transcript
            }
        }
        .navigationTitle(sessions.selected.flatMap { $0.title.isEmpty ? nil : $0.title } ?? String(localized: "Session"))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if sessions.loadedPage, let thread = sessions.selected {
                VStack(spacing: 8) {
                    if thread.loaded {
                        if !thread.available {
                            CodexStateLabel(thread: thread).font(.caption)
                        }
                        if sessions.draft.utf8.count > 65536 {
                            Text("Message too long. Send it in smaller parts.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        composer
                    } else {
                        Button {
                            sessions.read(resume: true)
                        } label: {
                            Text(sessions.reading ? String(localized: "Resuming…") : String(localized: "Resume session"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(sessions.reading || !sessions.online)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
    }

    private var composer: some View {
        @Bindable var sessions = sessions
        return HStack(alignment: .bottom, spacing: 10) {
            TextField("Message Codex", text: $sessions.draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .focused($editing)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 21))
                .overlay(RoundedRectangle(cornerRadius: 21).stroke(.quaternary))
                .disabled(sessions.sending)
            Button {
                sessions.send()
                editing = false
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 36))
                    .frame(width: 44, height: 44)
            }
            .disabled(!sessions.canSend)
            .accessibilityLabel("Send")
        }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if sessions.cursor != nil {
                            Button(sessions.loadingOlder ? String(localized: "Loading…") : String(localized: "Earlier messages")) {
                                loadingAnchor = sessions.messages.first?.id
                                following = false
                                sessions.earlier()
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(sessions.loadingOlder || !sessions.online)
                            .font(.subheadline)
                        }
                        ForEach(sessions.messages) { message in
                            MessageRow(message: message)
                        }
                        Color.clear.frame(height: 1)
                            .id("end")
                    }
                    .padding(.horizontal)
                    .padding(.top, 16)
                    .background {
                        GeometryReader { content in
                            let bottom = content.frame(in: .named("chat")).maxY
                            Color.clear.onChange(of: bottom) { _, value in
                                following = value <= viewport.size.height + 70
                            }
                        }
                    }
                }
                .coordinateSpace(name: "chat")
                .scrollDismissesKeyboard(.interactively)
                .onAppear { reader.scrollTo("end", anchor: .bottom) }
                .onChange(of: sessions.loadingOlder) { _, loading in
                    if !loading, let loadingAnchor {
                        reader.scrollTo(loadingAnchor, anchor: .top)
                        self.loadingAnchor = nil
                    }
                }
                .onChange(of: sessions.messages.last) { _, _ in
                    if following { reader.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: viewport.size.height) { _, _ in
                    if following { reader.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: sessions.scrollToLatest) { _, _ in
                    following = true
                    reader.scrollTo("end", anchor: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if !following {
                        Button("Latest message", systemImage: "arrow.down") {
                            following = true
                            withAnimation { reader.scrollTo("end", anchor: .bottom) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.circle)
                        .background(.regularMaterial, in: Circle())
                        .padding(.bottom, 8)
                    }
                }
            }
        }
    }
}

private struct MessageRow: View {
    let message: CodexMessage

    var body: some View {
        Group {
            if message.user {
                Text(verbatim: message.text.isEmpty ? String(localized: "Attachment") : message.text)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 11)
                    .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 19))
                    .padding(.leading, 32)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if message.text.isEmpty {
                ProgressView().controlSize(.small)
            } else {
                let segments = message.text.components(separatedBy: "```")
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(segments.indices, id: \.self) { i in
                        let segment = segments[i]
                        if i.isMultiple(of: 2) {
                            let text = segment.trimmingCharacters(in: .newlines)
                            if !text.isEmpty {
                                Text((try? AttributedString(markdown: text, options: .init(
                                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                                ))) ?? AttributedString(text))
                                    .lineSpacing(3)
                            }
                        } else {
                            let parts = segment.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
                            let code = String(parts.last ?? "")
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(parts.count == 2 && !parts[0].isEmpty ? String(parts[0]) : String(localized: "Code"))
                                        .font(.caption.monospaced())
                                    Spacer()
                                    Button("Copy code", systemImage: "doc.on.doc") {
                                        UIPasteboard.general.string = code
                                    }.labelStyle(.iconOnly)
                                }
                                .foregroundStyle(.secondary)
                                ScrollView(.horizontal) {
                                    Text(verbatim: code).font(.callout.monospaced()).fixedSize()
                                }
                            }
                            .padding(12)
                            .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 14))
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .accessibilityHint(message.user ? Text("Your message") : Text("Codex reply"))
        .contextMenu {
            Button("Copy message", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = message.text
            }
        }
    }
}
#endif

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let peerID: String
    @State private var following = true
    @State private var confirmKeepAlive = false
    @State private var loadingAnchor: String?
    @FocusState private var editing: Bool

    private var sessions: CodexSessions { model.codex }

    var body: some View {
        @Bindable var keepAlive = model.codexAlerts.keepAlive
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
        .toolbar {
            Button {
                if keepAlive.enabled {
                    keepAlive.setEnabled(false)
                } else {
                    confirmKeepAlive = true
                }
            } label: {
                if keepAlive.enabled {
                    Label("Turn off background location", systemImage: "location.fill")
                } else {
                    Label("Keep Codex connected", systemImage: "location")
                }
            }
            .confirmationDialog("Keep Codex connected", isPresented: $confirmKeepAlive, titleVisibility: .visible) {
                Button("Use approximate location") { keepAlive.setEnabled(true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Use location updates only while Codex is working to stay connected when the screen locks. Acrylius discards each update. This may use more battery.")
            }
            Button {
                Task {
                    let enabling = !model.codexAlerts.enabled
                    await model.codexAlerts.toggle()
                    if enabling && !model.codexAlerts.enabled {
                        sessions.issue = "Allow notifications for Acrylius in Settings."
                    }
                }
            } label: {
                if model.codexAlerts.enabled {
                    Label("Turn off Codex notifications", systemImage: "bell.fill")
                } else {
                    Label("Turn on Codex notifications", systemImage: "bell")
                }
            }
        }
        .alert("Background location is unavailable", isPresented: $keepAlive.unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check location access for Acrylius in Settings.")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if sessions.loadedPage, let thread = sessions.selected {
                VStack(spacing: 8) {
                    if thread.loaded {
                        if thread.state == "question" && sessions.prompts.isEmpty && sessions.online && !sessions.reading {
                            Text("Check Codex on your computer for a pending question.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !thread.available {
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
            TextField(sessions.steering ? String(localized: "Steer Codex") : String(localized: "Message Codex"),
                      text: $sessions.draft, axis: .vertical)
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
            .accessibilityLabel(sessions.steering ? Text("Steer Codex") : Text("Send"))
        }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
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
                            if let questions = message.questions {
                                let pending = sessions.unanswered(in: message)
                                if pending.isEmpty {
                                    Text(verbatim: questions.map(\.title).joined(separator: "\n"))
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.secondary)
                                } else {
                                    CodexQuestions(questions: pending, requestID: nil)
                                }
                            } else if let tool = message.tool {
                                CodexToolRow(id: message.id, tool: tool, detail: message.text)
                            } else {
                                MessageRow(message: message)
                                    .padding(.vertical, 6)
                            }
                        }
                        ForEach(sessions.prompts) { prompt in
                            CodexQuestions(questions: prompt.questions, requestID: prompt.id)
                        }
                        Color.clear.frame(height: 1)
                            .id("end")
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: sessions.expandedTools)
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

private struct CodexQuestions: View {
    @Environment(AppModel.self) private var model
    let questions: [CodexQuestion]
    let requestID: String?
    @State private var values: [String: String] = [:]
    @State private var custom: [String: String] = [:]

    private var canAnswer: Bool {
        let sessions = model.codex
        return sessions.canWrite && (requestID != nil || sessions.steering || sessions.selected?.available == true)
            && questions.allSatisfy { values[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: question.title).font(.body.weight(.medium))
                    ForEach(question.options.indices, id: \.self) { index in
                        let option = question.options[index]
                        let selected = values[question.id] == option
                        Button {
                            values[question.id] = option
                            custom[question.id] = nil
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                Text(verbatim: option).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    TextField("Your answer", text: Binding(
                        get: { custom[question.id] ?? "" },
                        set: {
                            custom[question.id] = $0
                            values[question.id] = $0
                        }
                    ), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .accessibilityLabel(Text(verbatim: question.title))
                }
            }
            Button("Submit answers") {
                model.codex.answer(questions, values: values, requestID: requestID)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canAnswer)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 16))
        .disabled(model.codex.sending)
    }
}

private struct CodexToolRow: View {
    @Environment(AppModel.self) private var model
    let id: String
    let tool: CodexTool
    let detail: String

    private var action: (title: LocalizedStringKey, symbol: String) {
        switch tool.kind {
        case "read": ("Read file", "doc.text")
        case "listFiles": ("List files", "folder")
        case "search": ("Search files", "magnifyingglass")
        case "commandExecution": ("Command", "terminal")
        case "fileChange": ("File changes", "pencil")
        case "webSearch": ("Web search", "globe")
        case "imageView": ("View image", "photo")
        case "imageGeneration": ("Generate image", "photo.badge.plus")
        case "collabAgentToolCall": ("Agent", "person.2")
        case "sleep": ("Wait", "clock")
        default: ("Tool", "wrench.and.screwdriver")
        }
    }

    var body: some View {
        if tool.hasDetails == true {
            DisclosureGroup(isExpanded: Binding(
                get: { model.codex.expandedTools[id] != nil },
                set: { model.codex.setToolExpanded(id, $0) }
            )) {
                if case let .loaded(details) = model.codex.expandedTools[id] {
                    if let input = details?.input { block("Input", input) }
                    if let output = details?.output { block("Output", output) }
                    if details?.input == nil && details?.output == nil {
                        Text("Tool details are unavailable.").font(.caption).foregroundStyle(.secondary)
                    }
                } else if case .loading = model.codex.expandedTools[id] {
                    ProgressView().controlSize(.small)
                }
            } label: {
                summary
            }
            .clipped()
            .disabled(!model.codex.online)
        } else {
            summary
        }
    }

    private func block(_ title: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
    }

    private var summary: some View {
        HStack(spacing: 8) {
            Image(systemName: action.symbol)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(action.title)
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            switch tool.status {
            case "inProgress":
                ProgressView().controlSize(.mini).accessibilityLabel("Working")
            case "failed":
                if let code = tool.exitCode, code != 0 {
                    Text("Exit code \(String(code))").foregroundStyle(.red)
                } else {
                    Text("Failed").foregroundStyle(.red)
                }
            case "declined": Text("Declined")
            case "interrupted": Text("Interrupted")
            default:
                if let ms = tool.durationMs, ms >= 100 {
                    Text(Duration.milliseconds(ms).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))))
                        .monospacedDigit()
                }
                Image(systemName: "checkmark").accessibilityLabel("Done")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

private struct MessageRow: View {
    let message: CodexMessage

    var body: some View {
        Group {
            if message.user {
                Text(verbatim: message.text.isEmpty ? String(localized: "Attachment") : message.displayText)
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
                    if message.phase == "final_answer" {
                        HStack(spacing: 10) {
                            Text("Final answer")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .fixedSize(horizontal: false, vertical: true)
                                .layoutPriority(1)
                                .accessibilityAddTraits(.isHeader)
                            Rectangle().fill(.quaternary).frame(height: 1)
                        }
                    } else if message.phase == "partial_answer" {
                        Text("Partial answer").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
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
        .font(message.phase == "commentary" ? .callout : .body)
        .foregroundStyle(message.phase == "commentary" ? Color.secondary : Color.primary)
        .padding(.leading, message.phase == "commentary" ? 12 : 0)
        .overlay(alignment: .leading) {
            if message.phase == "commentary" {
                Capsule().fill(.quaternary).frame(width: 2)
            }
        }
        .textSelection(.enabled)
        .accessibilityHint(message.phase == "commentary" ? Text("Commentary") :
            (message.user ? Text("Your message") : Text("Codex reply")))
        .contextMenu {
            Button("Copy message", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = message.displayText
            }
        }
    }
}
#endif

import Foundation
import Observation

struct CodexConversation: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let project: String
    let updatedAt: Int
    var state: String
    let writable: Bool

    var loaded: Bool { state != "notLoaded" }
    var available: Bool { state == "idle" && writable }
}

struct CodexMessage: Decodable, Equatable, Identifiable {
    let id: String
    let user: Bool
    var text: String
    var phase: String?
    var tool: CodexTool?
    var questions: [CodexQuestion]?

    var replies: [CodexReply] {
        user ? CodexReply.parse(text) : []
    }

    var displayText: String {
        let answers = replies
        if answers.isEmpty { return text }
        return answers.map { "\($0.question)\n\($0.answer)" }.joined(separator: "\n\n")
    }
}

struct CodexQuestion: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let options: [String]
}

struct CodexPrompt: Decodable, Equatable, Identifiable {
    let id: String
    let questions: [CodexQuestion]
}

struct CodexReply: Codable {
    let questionItemId: String
    let question: String
    let answer: String

    private static let start = "<send_user_message_question_reply>"
    private static let end = "</send_user_message_question_reply>"

    static func encode(_ answers: [Self]) -> String? {
        guard let data = try? JSONEncoder().encode(answers) else { return nil }
        return "\(start)\n\(String(decoding: data, as: UTF8.self))\n\(end)"
    }

    static func parse(_ text: String) -> [Self] {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("# Context from my IDE setup:\n"),
           let marker = text.range(of: "\n## My request for Codex:\n", options: .backwards) {
            text = text[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.hasPrefix(start), text.hasSuffix(end) else { return [] }
        let data = Data(text.dropFirst(start.count).dropLast(end.count).utf8)
        let decoder = JSONDecoder()
        if let many = try? decoder.decode([Self].self, from: data) { return many }
        if let one = try? decoder.decode(Self.self, from: data) { return [one] }
        return []
    }
}

struct CodexTool: Decodable, Equatable {
    let kind: String
    let status: String
    let exitCode: Int?
    let durationMs: Int?
    let hasDetails: Bool?
}

struct CodexToolDetails: Decodable, Equatable {
    let input: String?
    let output: String?
}

struct CodexFrame: Decodable {
    let id: Int?
    let method: String?
    let result: Payload?
    let params: Payload?
    let error: Failure?

    struct Failure: Decodable { let message: String }

    struct Payload: Decodable {
        let threads: [CodexConversation]?
        let thread: CodexConversation?
        let messages: [CodexMessage]?
        let details: CodexToolDetails?
        let cursor: String?
        let threadId: String?
        let turnId: String?
        let prompt: CodexPrompt?
        let requestId: String?
        let state: String?
        let status: String?
        let message: CodexMessage?
        let itemId: String?
        let delta: String?
    }
}

private struct CodexRequest: Encodable {
    let id: Int
    let method: String
    let params: [String: String]
}

@MainActor @Observable
final class CodexSessions {
    enum ToolDisplay: Equatable {
        case loading
        case loaded(CodexToolDetails?)
    }

    private(set) var threads: [CodexConversation] = []
    private(set) var selected: CodexConversation?
    private(set) var messages: [CodexMessage] = []
    private(set) var expandedTools: [String: ToolDisplay] = [:]
    private(set) var prompts: [CodexPrompt] = []
    private(set) var activeTurnID: String?
    private var answered = Set<String>()
    private(set) var cursor: String?
    private(set) var online = false
    private(set) var reading = false
    private(set) var loadingOlder = false
    private(set) var listing = false
    private(set) var sending = false
    private(set) var loadedPage = false
    var issue: String?
    var draft = ""
    var scrollToLatest = 0

    private(set) var connecting = false
    @ObservationIgnored private(set) var peer: String?
    @ObservationIgnored private var outgoing: AsyncStream<FfiEvent>.Continuation?
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var pending: [Int: CodexRequest] = [:]
    @ObservationIgnored private var drafts: [String: String] = [:]
    @ObservationIgnored private var duringRead: [CodexFrame] = []
    @ObservationIgnored var onProgress: ((CodexProgress?, Bool) -> Void)?
    @ObservationIgnored var onTurnRunning: ((Bool) -> Void)?
    private(set) var progress: CodexProgress?
    private(set) var turnRunning = false {
        didSet { if turnRunning != oldValue { onTurnRunning?(turnRunning) } }
    }

    private func report(_ next: CodexProgress?, live: Bool = false) {
        turnRunning = next == .working && activeTurnID != nil
        guard progress != next else { return }
        progress = next
        onProgress?(next, live && next != nil && next != .working)
    }

    private func updateProgress(live: Bool = true, completion: String? = nil) {
        guard let selected, selected.loaded, loadedPage else { return report(nil) }
        if completion == "failed" {
            report(.failed, live: live)
        } else if completion == "interrupted" {
            report(.interrupted, live: live)
        } else if selected.state == "approval" {
            report(.approval, live: live)
        } else if selected.state == "question" || !prompts.isEmpty ||
                    messages.contains(where: { $0.questions != nil && !unanswered(in: $0).isEmpty }) {
            report(.question, live: live)
        } else if completion != nil {
            report(.completed, live: live)
        } else if selected.state == "active" || activeTurnID != nil {
            report(.working)
        } else {
            report(nil)
        }
    }

    func start(peer: String) -> AsyncStream<FfiEvent> {
        end()
        self.peer = peer
        let (stream, continuation) = AsyncStream<FfiEvent>.makeStream()
        outgoing = continuation
        retry()
        return stream
    }

    private func submit(_ ty: String, _ body: Data = Data()) {
        guard let peer else { return }
        outgoing?.yield(.pluginCommand(peer: peer, cap: capCodex(), ty: ty, body: body))
    }

    func retry() {
        guard peer != nil else { return }
        disconnected()
        connecting = true
        submit("open")
    }

    func end() {
        submit("close")
        outgoing?.finish()
        outgoing = nil
        peer = nil
        clear()
    }

    func ingest(_ event: FfiUiEvent) {
        guard let peer else { return }
        switch event {
        case let .plugin(id, cap, ty, body) where id == peer && cap == capCodex():
            switch ty {
            case "avail" where !online && !connecting: retry()
            case "json" where connecting || online:
                guard let frame = try? JSONDecoder().decode(CodexFrame.self, from: body) else {
                    disconnected()
                    return
                }
                receive(frame)
            case "offline", "err": disconnected()
            default: break
            }
        case .peerUnreachable(peer): disconnected()
        case .revoked(peer): end()
        default: break
        }
    }

    var steering: Bool {
        selected?.state == "active" && activeTurnID != nil
    }

    var canWrite: Bool {
        online && loadedPage && !reading && !sending && selected?.writable == true
    }

    var canSend: Bool {
        canWrite && (selected?.available == true || steering)
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && draft.utf8.count <= 65536
    }

    private func request(_ method: String, _ params: [String: String] = [:]) {
        guard online, outgoing != nil else { return }
        serial += 1
        let request = CodexRequest(id: serial, method: method, params: params)
        pending[serial] = request
        do {
            submit("json", try JSONEncoder().encode(request))
        } catch {
            disconnected()
            issue = "Couldn’t encode the request."
        }
    }

    private func disconnected() {
        report(nil)
        expandedTools.removeAll()
        prompts.removeAll()
        activeTurnID = nil
        connecting = false
        if sending { issue = "Delivery uncertain. Check the conversation before sending again." }
        online = false
        listing = false
        sending = false
        reading = false
        loadingOlder = false
        pending.removeAll()
        duringRead.removeAll()
    }

    private func clear() {
        disconnected()
        close()
        drafts.removeAll()
        threads = []
        issue = nil
    }

    func refresh() {
        guard online, !listing else { return }
        listing = true
        request("thread/list", ["tools": "1"])
    }

    func reload() async {
        issue = nil
        refresh()
        while listing && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func open(_ thread: CodexConversation) {
        selected = thread
        issue = nil
        draft = drafts[thread.id] ?? ""
        read()
    }

    func read(resume: Bool = false) {
        guard let selected, online, !reading else { return }
        reading = true
        request(resume ? "thread/resume" : "thread/read", ["threadId": selected.id])
    }

    func earlier() {
        guard let selected, online, !reading, !loadingOlder, let cursor else { return }
        loadingOlder = true
        request("thread/turns/list", ["threadId": selected.id, "cursor": cursor])
    }

    func setToolExpanded(_ id: String, _ expanded: Bool) {
        pending = pending.filter { $0.value.params["itemId"] != id }
        guard expanded else {
            expandedTools[id] = nil
            return
        }
        guard online, let selected,
              messages.contains(where: { $0.id == id && $0.tool?.hasDetails == true }) else { return }
        if expandedTools[id] == nil { expandedTools[id] = .loading }
        request("tool/read", ["threadId": selected.id, "itemId": id])
    }

    func close() {
        guard let selected else { return }
        report(nil)
        drafts[selected.id] = draft.isEmpty ? nil : draft
        pending = pending.filter { $0.value.method == "thread/list" }
        duringRead.removeAll()
        request("thread/unsubscribe", ["threadId": selected.id])
        self.selected = nil
        cursor = nil
        messages = []
        expandedTools.removeAll()
        prompts.removeAll()
        answered.removeAll()
        activeTurnID = nil
        draft = ""
        loadedPage = false
        reading = false
        loadingOlder = false
        sending = false
        issue = nil
    }

    func send() {
        guard canSend else { return }
        sendText(draft)
    }

    private func sendText(_ text: String) {
        guard let selected else { return }
        sending = true
        if !steering { report(.working) }
        issue = nil
        scrollToLatest += 1
        var params = ["threadId": selected.id, "text": text]
        if steering { params["expectedTurnId"] = activeTurnID }
        request(steering ? "turn/steer" : "turn/start", params)
    }

    func unanswered(in message: CodexMessage) -> [CodexQuestion] {
        guard let questions = message.questions, selected?.loaded == true else { return [] }
        if let activeTurnID {
            guard message.id.hasPrefix(activeTurnID + "/") else { return [] }
        } else if selected?.state != "idle" || messages.last?.id != message.id {
            return []
        }
        let itemID = message.id.split(separator: "/", maxSplits: 1).last.map(String.init)
        if let itemID, answered.contains(itemID) { return [] }
        return questions.filter { !answered.contains($0.id) }
    }

    func answer(_ questions: [CodexQuestion], values: [String: String], requestID: String?) {
        guard canWrite, let selected, !questions.isEmpty,
              questions.allSatisfy({ values[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false })
        else { return }
        guard values.values.reduce(0, { $0 + $1.utf8.count }) <= 65536 else {
            issue = "Message too long. Send it in smaller parts."
            return
        }
        if let requestID {
            guard prompts.contains(where: { $0.id == requestID && $0.questions == questions }) else { return }
            var params = ["threadId": selected.id, "requestId": requestID]
            for (index, question) in questions.enumerated() {
                params[String(index)] = values[question.id]
            }
            sending = true
            issue = nil
            request("question/answer", params)
        } else {
            guard (selected.available || steering), messages.contains(where: { unanswered(in: $0) == questions }) else { return }
            let replies = questions.map {
                CodexReply(questionItemId: $0.id, question: $0.title, answer: values[$0.id] ?? "")
            }
            guard let text = CodexReply.encode(replies), text.utf8.count <= 65536 else {
                issue = "Message too long. Send it in smaller parts."
                return
            }
            sendText(text)
        }
    }

    private func receive(_ frame: CodexFrame) {
        if frame.method == "ready" {
            guard connecting else { return }
            connecting = false
            online = true
            refresh()
            read()
            return
        }
        guard online else { return }
        if frame.method == "refresh" {
            refresh()
            return
        }
        if let method = frame.method, let params = frame.params {
            if reading, params.threadId == selected?.id {
                duringRead.append(frame)
                return
            }
            event(method, params)
            return
        }
        guard let id = frame.id, let request = pending.removeValue(forKey: id) else { return }
        if request.method == "thread/unsubscribe" { return }
        if let error = frame.error { issue = error.message }
        let result = frame.result
        switch request.method {
        case "thread/list":
            listing = false
            guard let list = result?.threads else { return }
            threads = list.sorted { $0.updatedAt > $1.updatedAt }
        case "thread/read", "thread/resume":
            reading = false
            let updates = duringRead
            duringRead.removeAll()
            defer { updates.forEach(receive) }
            guard let thread = result?.thread, let page = result?.messages else {
                loadedPage = false
                report(nil)
                return
            }
            selected = thread
            activeTurnID = result?.turnId
            if let index = threads.firstIndex(where: { $0.id == thread.id }) { threads[index] = thread }
            var seen = Set<String>()
            let latest = page.filter { seen.insert($0.id).inserted }
            answered.formUnion(latest.flatMap(\.replies).map(\.questionItemId))
            if let first = latest.first, let overlap = messages.firstIndex(where: { $0.id == first.id }) {
                messages.replaceSubrange(overlap..., with: latest)
                if overlap == 0 { cursor = result?.cursor }
            } else {
                messages = latest
                cursor = result?.cursor
            }
            loadedPage = true
            updateProgress(live: false)
        case "thread/turns/list":
            loadingOlder = false
            guard let page = result?.messages else { return }
            var seen = Set(messages.map(\.id))
            messages.insert(contentsOf: page.filter { seen.insert($0.id).inserted }, at: 0)
            cursor = result?.cursor
        case "tool/read":
            guard let item = request.params["itemId"] else { return }
            expandedTools[item] = .loaded(result?.details)
        case "question/answer":
            sending = false
            if result != nil {
                prompts.removeAll { $0.id == request.params["requestId"] }
                updateProgress()
            }
        case "turn/start", "turn/steer":
            sending = false
            if result != nil, let text = request.params["text"] {
                answered.formUnion(CodexReply.parse(text).map(\.questionItemId))
                if draft == text { draft = "" }
                if progress == .question { updateProgress() }
            } else if request.method == "turn/start" {
                updateProgress(live: false)
            }
        default: break
        }
    }

    private func event(_ method: String, _ data: CodexFrame.Payload) {
        guard let id = data.threadId else { return }
        if method == "thread/status/changed", let state = data.state {
            if let index = threads.firstIndex(where: { $0.id == id }) { threads[index].state = state }
            if selected?.id == id {
                let wasLoaded = selected?.loaded
                selected?.state = state
                if state == "notLoaded" || state == "idle" {
                    turnRunning = false
                    activeTurnID = nil
                    prompts.removeAll()
                }
                if wasLoaded == false && state != "notLoaded" { read() }
                if state != "idle" { updateProgress() }
            }
            return
        }
        guard id == selected?.id else { return }
        switch method {
        case "question/asked":
            if let prompt = data.prompt, !prompts.contains(where: { $0.id == prompt.id }) {
                prompts.append(prompt)
                scrollToLatest += 1
                updateProgress()
            }
        case "serverRequest/resolved":
            prompts.removeAll { $0.id == data.requestId }
            updateProgress()
        case "turn/started":
            activeTurnID = data.turnId
            selected?.state = "active"
            updateProgress()
        case "turn/completed":
            if let activeTurnID, let turn = data.turnId, turn != activeTurnID { return }
            activeTurnID = nil
            prompts.removeAll()
            if selected?.loaded == true { selected?.state = "idle" }
            if data.status == "failed" { issue = "This turn failed. Check Codex on the host." }
            if progress?.finished == false { updateProgress(completion: data.status ?? "completed") }
            refresh()
        case "item/started", "item/completed":
            guard var message = data.message else { return }
            answered.formUnion(message.replies.map(\.questionItemId))
            if let index = messages.lastIndex(where: { $0.id == message.id }) {
                let previous = messages[index]
                message.phase = message.phase ?? previous.phase
                message.questions = message.questions ?? previous.questions
                if method == "item/started" {
                    if previous.tool != nil { return }
                    if !previous.text.isEmpty { message.text = previous.text }
                }
                messages[index] = message
                if method == "item/completed", expandedTools[message.id] != nil {
                    setToolExpanded(message.id, true)
                }
            } else {
                messages.append(message)
            }
            if message.questions != nil || (message.user && progress == .question) { updateProgress() }
        case "item/agentMessage/delta":
            guard let key = data.itemId, let delta = data.delta else { return }
            if let index = messages.lastIndex(where: { $0.id == key }) {
                messages[index].text += delta
            } else {
                messages.append(CodexMessage(id: key, user: false, text: delta))
            }
        default: break
        }
    }
}

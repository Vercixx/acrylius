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
        let cursor: String?
        let threadId: String?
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
    private(set) var threads: [CodexConversation] = []
    private(set) var selected: CodexConversation?
    private(set) var messages: [CodexMessage] = []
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
    @ObservationIgnored private var peer: String?
    @ObservationIgnored private var outgoing: AsyncStream<FfiEvent>.Continuation?
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var pending: [Int: CodexRequest] = [:]
    @ObservationIgnored private var drafts: [String: String] = [:]
    @ObservationIgnored private var duringRead: [CodexFrame] = []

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

    var canSend: Bool {
        online && loadedPage && selected?.available == true && !reading && !sending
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
        request("thread/list")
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

    func close() {
        guard let selected else { return }
        drafts[selected.id] = draft.isEmpty ? nil : draft
        pending = pending.filter { $0.value.method == "thread/list" }
        duringRead.removeAll()
        request("thread/unsubscribe", ["threadId": selected.id])
        self.selected = nil
        cursor = nil
        messages = []
        draft = ""
        loadedPage = false
        reading = false
        loadingOlder = false
        sending = false
        issue = nil
    }

    func send() {
        guard canSend, let selected else { return }
        sending = true
        issue = nil
        scrollToLatest += 1
        request("turn/start", ["threadId": selected.id, "text": draft])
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
                return
            }
            selected = thread
            if let index = threads.firstIndex(where: { $0.id == thread.id }) { threads[index] = thread }
            var seen = Set<String>()
            let latest = page.filter { seen.insert($0.id).inserted }
            if let first = latest.first, let overlap = messages.firstIndex(where: { $0.id == first.id }) {
                messages.replaceSubrange(overlap..., with: latest)
                if overlap == 0 { cursor = result?.cursor }
            } else {
                messages = latest
                cursor = result?.cursor
            }
            loadedPage = true
        case "thread/turns/list":
            loadingOlder = false
            guard let page = result?.messages else { return }
            var seen = Set(messages.map(\.id))
            messages.insert(contentsOf: page.filter { seen.insert($0.id).inserted }, at: 0)
            cursor = result?.cursor
        case "turn/start":
            sending = false
            if result != nil, draft == request.params["text"] { draft = "" }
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
                if wasLoaded == false && state != "notLoaded" { read() }
            }
            return
        }
        guard id == selected?.id else { return }
        switch method {
        case "turn/started": selected?.state = "active"
        case "turn/completed":
            if selected?.loaded == true { selected?.state = "idle" }
            if data.status == "failed" { issue = "This turn failed. Check Codex on the host." }
            refresh()
        case "item/started", "item/completed":
            guard let message = data.message else { return }
            if let index = messages.lastIndex(where: { $0.id == message.id }) {
                if method == "item/completed" || messages[index].text.isEmpty { messages[index] = message }
            } else {
                messages.append(message)
            }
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

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use acrylius_core::plugins::codex::{CAP, MAX_RESPONSE};
use acrylius_core::proto::ids::DeviceId;
use acrylius_core::vocab::{Event, LocalCommand, UiEvent};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::net::UnixStream;
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::timeout;
use tokio_tungstenite::{WebSocketStream, client_async, tungstenite::Message};

type Events = mpsc::UnboundedSender<Event>;
type Socket = WebSocketStream<UnixStream>;
const TIMEOUT: Duration = Duration::from_secs(30);

pub struct Bridge {
    events: Events,
    workers: HashMap<DeviceId, (mpsc::Sender<Vec<u8>>, JoinHandle<()>)>,
}

impl Bridge {
    pub fn new(events: Events) -> Self {
        Self {
            events,
            workers: HashMap::new(),
        }
    }

    fn close(&mut self, peer: &DeviceId) {
        if let Some((_, task)) = self.workers.remove(peer) {
            task.abort();
        }
    }

    pub fn handle(&mut self, event: &UiEvent) -> bool {
        match event {
            UiEvent::Revoked { peer } | UiEvent::PeerUnreachable { peer } => self.close(peer),
            UiEvent::Plugin {
                peer,
                cap,
                ty,
                body,
            } if cap == CAP => {
                match ty.as_str() {
                    "open" => {
                        self.close(peer);
                        let (tx, rx) = mpsc::channel(8);
                        let phone = Phone {
                            peer: peer.clone(),
                            events: self.events.clone(),
                        };
                        let task = tokio::spawn(async move {
                            let _ = run(&phone, rx).await;
                            phone.send("offline", Vec::new());
                        });
                        self.workers.insert(peer.clone(), (tx, task));
                    }
                    "close" => self.close(peer),
                    "json"
                        if !self
                            .workers
                            .get(peer)
                            .is_some_and(|(tx, _)| tx.try_send(body.clone()).is_ok()) =>
                    {
                        self.close(peer);
                        Phone {
                            peer: peer.clone(),
                            events: self.events.clone(),
                        }
                        .send("offline", Vec::new());
                    }
                    _ => {}
                }
                return true;
            }
            _ => {}
        }
        false
    }
}

struct Phone {
    peer: DeviceId,
    events: Events,
}

impl Phone {
    fn send(&self, ty: &str, body: Vec<u8>) {
        let _ = self.events.send(Event::Local(LocalCommand::Plugin {
            peer: self.peer.clone(),
            cap: CAP.into(),
            ty: ty.into(),
            body,
        }));
    }

    fn json(&self, value: &Value) -> Result<(), Failure> {
        let mut bytes = value.to_string().into_bytes();
        if bytes.len() > MAX_RESPONSE {
            let Some(id) = value["id"].as_u64() else {
                return Err(Failure::Offline);
            };
            bytes = json!({"id":id,"error":{"message":"This response is too large to display."}})
                .to_string()
                .into_bytes();
        }
        self.send("json", bytes);
        Ok(())
    }
}

#[derive(Debug)]
enum Failure {
    Offline,
    Rejected(&'static str),
}

#[derive(Deserialize)]
struct Request {
    id: u64,
    method: String,
    params: HashMap<String, String>,
}

async fn connect() -> Result<Socket, Failure> {
    let home = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".codex")))
        .ok_or(Failure::Offline)?;
    let stream = UnixStream::connect(home.join("app-server-control/app-server-control.sock"))
        .await
        .map_err(|_| Failure::Offline)?;
    client_async("ws://localhost/", stream)
        .await
        .map(|(ws, _)| ws)
        .map_err(|_| Failure::Offline)
}

async fn run(phone: &Phone, mut requests: mpsc::Receiver<Vec<u8>>) -> Result<(), Failure> {
    let socket = timeout(TIMEOUT, connect())
        .await
        .map_err(|_| Failure::Offline)??;
    let mut session = Session::new(socket, phone);
    timeout(TIMEOUT, session.initialize())
        .await
        .map_err(|_| Failure::Offline)??;
    phone.json(&json!({"method":"ready"}))?;
    loop {
        tokio::select! {
            body = requests.recv() => {
                let body = body.ok_or(Failure::Offline)?;
                let req: Request = serde_json::from_slice(&body).map_err(|_| Failure::Offline)?;
                let response = match timeout(TIMEOUT, session.handle(&req)).await {
                    Ok(Ok(value)) => json!({"id":req.id, "result":value}),
                    Ok(Err(Failure::Rejected(message))) => json!({"id":req.id, "error":{"message":message}}),
                    _ => return Err(Failure::Offline),
                };
                phone.json(&response)?;
            }
            event = session.next() => { event?; }
        }
    }
}

struct Session<'a> {
    socket: Socket,
    phone: &'a Phone,
    sequence: u64,
    visible: HashSet<String>,
    current: Option<String>,
    subscribed: bool,
    include_tools: bool,
    questions: HashMap<String, Vec<String>>,
}

impl<'a> Session<'a> {
    fn new(socket: Socket, phone: &'a Phone) -> Self {
        Self {
            socket,
            phone,
            sequence: 0,
            visible: HashSet::new(),
            current: None,
            subscribed: false,
            include_tools: false,
            questions: HashMap::new(),
        }
    }

    async fn initialize(&mut self) -> Result<(), Failure> {
        self.call(
            "initialize",
            json!({"clientInfo":{
                "name":"vercixx_acrylius", "version":env!("CARGO_PKG_VERSION")
            }}),
        )
        .await?;
        self.send(json!({"method":"initialized"})).await
    }

    async fn send(&mut self, value: Value) -> Result<(), Failure> {
        self.socket
            .send(Message::Text(value.to_string().into()))
            .await
            .map_err(|_| Failure::Offline)
    }

    async fn call(&mut self, method: &str, params: Value) -> Result<Value, Failure> {
        self.sequence += 1;
        self.send(json!({"method":method, "id":self.sequence, "params":params}))
            .await?;
        loop {
            let mut response = self.next().await?;
            if response["id"] == self.sequence && response.get("method").is_none() {
                return response
                    .get_mut("result")
                    .map(Value::take)
                    .ok_or(Failure::Rejected(
                        "Codex declined the request. Refresh and try again.",
                    ));
            }
        }
    }

    async fn next(&mut self) -> Result<Value, Failure> {
        match self.socket.next().await {
            Some(Ok(Message::Text(text))) => {
                let event: Value = serde_json::from_str(&text).map_err(|_| Failure::Offline)?;
                if event.get("id").is_none() {
                    self.notify(&event)?;
                } else if event["method"] == "item/tool/requestUserInput" {
                    self.ask(&event["id"], &event["params"])?;
                }
                Ok(event)
            }
            Some(Ok(Message::Ping(_) | Message::Pong(_))) => Ok(Value::Null),
            _ => Err(Failure::Offline),
        }
    }

    fn ask(&mut self, request: &Value, params: &Value) -> Result<(), Failure> {
        let Some(id) = self.current.as_deref() else {
            return Ok(());
        };
        if params["threadId"] != id || !(request.is_string() || request.is_number()) {
            return Ok(());
        }
        let mut keys = Vec::new();
        let mut questions = Vec::new();
        for q in array(&params["questions"]) {
            let (Some(key), Some(title)) = (q["id"].as_str(), q["question"].as_str()) else {
                return Ok(());
            };
            if q["isSecret"] == true {
                return Ok(());
            }
            keys.push(key.to_owned());
            let options: Vec<_> = array(&q["options"])
                .filter_map(|o| o["label"].as_str())
                .collect();
            questions.push(json!({"id":key,"title":title,"options":options}));
        }
        if keys.is_empty() {
            return Ok(());
        }
        let key = request.to_string();
        self.questions.insert(key.clone(), keys);
        self.phone.json(&json!({"method":"question/asked","params":{
            "threadId":id,"prompt":{"id":key,"questions":questions}
        }}))
    }

    async fn answer(&mut self, req: &Request) -> Result<Value, Failure> {
        let expired = Failure::Rejected("This question is no longer pending.");
        let Some(key) = req.params.get("requestId") else {
            return Err(expired);
        };
        let Some(keys) = self.questions.get(key) else {
            return Err(expired);
        };
        let mut answers = json!({});
        for (index, id) in keys.iter().enumerate() {
            let text = req
                .params
                .get(&index.to_string())
                .filter(|s| !s.trim().is_empty() && s.len() <= 65536)
                .ok_or(Failure::Rejected("Answer each question before sending."))?;
            answers[id] = json!({"answers":[text]});
        }
        let id: Value = serde_json::from_str(key).map_err(|_| Failure::Offline)?;
        self.questions.remove(key);
        self.send(json!({"id":id,"result":{"answers":answers}}))
            .await?;
        Ok(json!({}))
    }

    fn notify(&mut self, event: &Value) -> Result<(), Failure> {
        let p = &event["params"];
        let method = event["method"].as_str().unwrap_or_default();
        if method == "thread/started" && interactive(&p["thread"]) {
            return self.phone.json(&json!({"method":"refresh"}));
        }
        let Some(id) = p["threadId"].as_str() else {
            return Ok(());
        };
        let mut data = match method {
            "thread/status/changed" if self.visible.contains(id) => {
                let state = status(&p["status"]);
                if state == "notLoaded" && self.current.as_deref() == Some(id) {
                    self.subscribed = false;
                    self.questions.clear();
                }
                json!({"state":state})
            }
            "serverRequest/resolved" if self.current.as_deref() == Some(id) => {
                let key = p["requestId"].to_string();
                if self.questions.remove(&key).is_none() {
                    return Ok(());
                }
                json!({"requestId":key})
            }
            _ if !self.subscribed || self.current.as_deref() != Some(id) => return Ok(()),
            "item/started" | "item/completed" => {
                let Some(item) = self.message(&p["turnId"], &p["item"], method == "item/started")
                else {
                    return Ok(());
                };
                json!({"message":item})
            }
            "item/agentMessage/delta" => {
                let (Some(turn), Some(item)) = (p["turnId"].as_str(), p["itemId"].as_str()) else {
                    return Ok(());
                };
                json!({"itemId":format!("{turn}/{item}"),"delta":p["delta"]})
            }
            "turn/started" | "turn/completed" => {
                if method == "turn/completed" {
                    self.questions.clear();
                }
                json!({"status":p["turn"]["status"],"turnId":p["turn"]["id"]})
            }
            _ => return Ok(()),
        };
        data["threadId"] = json!(id);
        self.phone.json(&json!({"method":method, "params":data}))
    }

    async fn list(&mut self) -> Result<Value, Failure> {
        let mut loaded = HashSet::new();
        let mut cursor = Value::Null;
        loop {
            let page = self
                .call("thread/loaded/list", json!({"cursor":cursor}))
                .await?;
            loaded.extend(
                array(&page["data"])
                    .filter_map(Value::as_str)
                    .map(str::to_owned),
            );
            cursor = page["nextCursor"].clone();
            if cursor.as_str().is_none_or(str::is_empty) {
                break;
            }
        }
        let recent = self
            .call(
                "thread/list",
                json!({"limit":30,"sortKey":"updated_at","currentAccountOnly":true}),
            )
            .await?;
        let mut threads = HashMap::new();
        for thread in array(&recent["data"]).filter(|t| interactive(t)) {
            if let Some(id) = thread["id"].as_str() {
                loaded.remove(id);
                threads.insert(id.to_owned(), summary(thread));
            }
        }
        for id in loaded {
            match self.call("thread/read", json!({"threadId":id})).await {
                Ok(data) if interactive(&data["thread"]) => {
                    threads.insert(id, summary(&data["thread"]));
                }
                Err(Failure::Offline) => return Err(Failure::Offline),
                _ => {}
            }
        }
        self.visible = threads.keys().chain(self.current.iter()).cloned().collect();
        Ok(json!({"threads":threads.into_values().collect::<Vec<_>>()}))
    }

    async fn history(&mut self, cursor: Option<&str>) -> Result<Value, Failure> {
        let page = self.call("thread/turns/list", json!({
            "threadId":self.current, "cursor":cursor, "limit":8, "sortDirection":"desc", "itemsView":"full"
        })).await?;
        let messages: Vec<_> = array(&page["data"])
            .rev()
            .flat_map(|turn| {
                array(&turn["items"]).filter_map(|item| self.message(&turn["id"], item, false))
            })
            .collect();
        let active = array(&page["data"])
            .find(|t| t["status"] == "inProgress")
            .map(|t| &t["id"]);
        Ok(json!({"messages":messages,"cursor":page["nextCursor"],"turnId":active}))
    }

    async fn leave(&mut self) -> Result<(), Failure> {
        if self.subscribed {
            self.call("thread/unsubscribe", json!({"threadId":self.current}))
                .await?;
        }
        self.current = None;
        self.subscribed = false;
        self.questions.clear();
        Ok(())
    }

    async fn tool(&mut self, key: &str) -> Result<Value, Failure> {
        let unavailable = Failure::Rejected("Tool details are unavailable.");
        let Some((turn, id)) = key.split_once('/') else {
            return Err(unavailable);
        };
        let mut cursor = Value::Null;
        loop {
            let page = self.call("thread/items/list", json!({
                "threadId":self.current, "turnId":turn, "cursor":cursor, "limit":100, "sortDirection":"desc"
            })).await?;
            if let Some(entry) =
                array(&page["data"]).find(|e| e["turnId"] == turn && e["item"]["id"] == id)
            {
                return tool_details(&entry["item"]).ok_or(unavailable);
            }
            let next = &page["nextCursor"];
            if next.as_str().is_none_or(str::is_empty) || next == &cursor {
                return Err(unavailable);
            }
            cursor = next.clone();
        }
    }

    fn message(&self, turn: &Value, item: &Value, started: bool) -> Option<Value> {
        let id = format!("{}/{}", turn.as_str()?, item["id"].as_str()?);
        match item["type"].as_str()? {
            "userMessage" => {
                let text = array(&item["content"])
                    .filter(|part| part["type"] == "text")
                    .filter_map(|part| part["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n");
                Some(json!({"id":id,"user":true,"text":text}))
            }
            "agentMessage" => {
                let mut message = json!({"id":id,"user":false,"text":item["text"].as_str()?});
                if let Some(phase) = item["phase"].as_str() {
                    message["phase"] = json!(phase);
                }
                if item["questions"].is_array() {
                    let questions: Vec<_> = array(&item["questions"])
                        .enumerate()
                        .filter_map(|(i, q)| {
                            let key =
                                json!(["request_user_input_async", item["id"], i]).to_string();
                            let options: Vec<_> =
                                array(&q["options"]).filter_map(Value::as_str).collect();
                            Some(json!({"id":key,"title":q["title"].as_str()?,"options":options}))
                        })
                        .collect();
                    if !questions.is_empty() {
                        message["questions"] = json!(questions);
                    }
                }
                Some(message)
            }
            kind if self.include_tools => {
                let (tool, detail) = tool_summary(kind, item)?;
                let status = match item["status"].as_str() {
                    Some(status @ ("failed" | "declined" | "interrupted")) => status,
                    _ if item["exitCode"].as_i64().is_some_and(|code| code != 0)
                        || item["success"] == false =>
                    {
                        "failed"
                    }
                    Some("inProgress" | "in_progress") => "inProgress",
                    _ if started => "inProgress",
                    _ => "completed",
                };
                Some(json!({
                    "id":id, "user":false, "text":detail.chars().take(120).collect::<String>(),
                    "tool":{"kind":tool, "status":status, "hasDetails":kind != "sleep",
                        "exitCode":item["exitCode"].as_i64(),
                        "durationMs":item["durationMs"].as_u64()}
                }))
            }
            _ => None,
        }
    }

    async fn handle(&mut self, req: &Request) -> Result<Value, Failure> {
        let method = req.method.as_str();
        if method == "thread/list" {
            self.include_tools = req.params.get("tools").is_some_and(|s| s == "1");
            return self.list().await;
        }
        let id = req
            .params
            .get("threadId")
            .filter(|id| self.visible.contains(*id))
            .ok_or(Failure::Rejected("Refresh the session list."))?;
        let selected = self.current.as_ref() == Some(id);
        let params = json!({"threadId":id});
        match method {
            "thread/read" | "thread/resume" => {
                if !selected {
                    self.leave().await?;
                }
                let mut data = self.call("thread/read", params).await?;
                if !interactive(&data["thread"]) {
                    return Err(Failure::Rejected("This session is unavailable."));
                }
                self.current = Some(id.clone());
                let loaded = matches!(
                    data["thread"]["status"]["type"].as_str(),
                    Some("idle" | "active")
                );
                if !self.subscribed && (method == "thread/resume" || loaded) {
                    data = self
                        .call("thread/resume", json!({"threadId":id, "excludeTurns":true}))
                        .await?;
                    self.subscribed = true;
                }
                let mut page = self.history(None).await?;
                page["thread"] = summary(&data["thread"]);
                Ok(page)
            }
            "thread/unsubscribe" if selected => {
                self.leave().await?;
                Ok(json!({}))
            }
            "thread/turns/list" if selected => {
                let cursor = req
                    .params
                    .get("cursor")
                    .filter(|s| !s.is_empty())
                    .ok_or(Failure::Rejected("Refresh the conversation."))?;
                self.history(Some(cursor)).await
            }
            "tool/read" if selected && self.include_tools => {
                let key = req
                    .params
                    .get("itemId")
                    .ok_or(Failure::Rejected("Tool details are unavailable."))?;
                self.tool(key).await
            }
            "question/answer" if selected && self.subscribed => self.answer(req).await,
            "turn/start" | "turn/steer" if selected && self.subscribed => {
                let text = req
                    .params
                    .get("text")
                    .filter(|s| !s.trim().is_empty() && s.len() <= 65536)
                    .ok_or(Failure::Rejected("Send between 1 and 65536 bytes of text."))?;
                let data = self.call("thread/read", params).await?;
                let t = &data["thread"];
                let steering = method == "turn/steer";
                let expected = if steering { "active" } else { "idle" };
                if !interactive(t)
                    || status(&t["status"]) != expected
                    || t["canAcceptDirectInput"] == false
                {
                    return Err(Failure::Rejected(
                        "Wait for this session to become available.",
                    ));
                }
                let mut input =
                    json!({"threadId":id,"input":[{"type":"text","text":text,"text_elements":[]}]});
                if steering {
                    let turn = req
                        .params
                        .get("expectedTurnId")
                        .filter(|s| !s.is_empty())
                        .ok_or(Failure::Rejected("Refresh the conversation."))?;
                    input["expectedTurnId"] = json!(turn);
                }
                self.call(method, input).await?;
                Ok(json!({}))
            }
            _ => Err(Failure::Rejected("This action is unavailable.")),
        }
    }
}

fn array(value: &Value) -> impl DoubleEndedIterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

fn interactive(thread: &Value) -> bool {
    matches!(
        thread["source"].as_str(),
        Some("cli" | "vscode" | "appServer")
    ) && thread["parentThreadId"].is_null()
}

fn status(value: &Value) -> &str {
    for flag in array(&value["activeFlags"]) {
        match flag.as_str() {
            Some("waitingOnApproval") => return "approval",
            Some("waitingOnUserInput") => return "question",
            _ => {}
        }
    }
    value["type"].as_str().unwrap_or("unavailable")
}

fn summary(thread: &Value) -> Value {
    let title: String = ["name", "preview"]
        .into_iter()
        .filter_map(|key| thread[key].as_str()?.trim().lines().next())
        .next()
        .unwrap_or_default()
        .chars()
        .take(140)
        .collect();
    let project = file_name(&thread["cwd"]);
    json!({
        "id":thread["id"], "title":title, "project":project, "updatedAt":thread["updatedAt"],
        "state":status(&thread["status"]), "writable":thread["canAcceptDirectInput"] != false
    })
}

fn file_name(path: &Value) -> &str {
    path.as_str()
        .and_then(|s| Path::new(s).file_name()?.to_str())
        .unwrap_or_default()
}

fn tool_summary<'a>(kind: &'a str, item: &'a Value) -> Option<(&'a str, &'a str)> {
    match kind {
        "commandExecution" => {
            let action = &item["commandActions"][0];
            match action["type"].as_str() {
                Some(action_type @ ("read" | "listFiles" | "search")) => {
                    Some((action_type, file_name(&action["path"])))
                }
                _ => Some((kind, "")),
            }
        }
        "fileChange" => Some((kind, file_name(&item["changes"][0]["path"]))),
        "imageView" => Some((kind, file_name(&item["path"]))),
        "mcpToolCall" | "dynamicToolCall" | "collabAgentToolCall" => {
            Some((kind, item["tool"].as_str()?))
        }
        "functionCallOutput" => Some((kind, item["name"].as_str()?)),
        "webSearch" | "imageGeneration" | "sleep" => Some((kind, "")),
        _ => None,
    }
}

fn tool_details(item: &Value) -> Option<Value> {
    fn display(value: &Value) -> Option<String> {
        match value {
            Value::Null => None,
            Value::String(text) => Some(text.clone()),
            _ => serde_json::to_string_pretty(value).ok(),
        }
    }

    fn content(value: &Value) -> Option<String> {
        if !value.is_array() {
            return display(value);
        }
        let parts: Vec<_> = array(value)
            .filter_map(|part| part["text"].as_str())
            .collect();
        (!parts.is_empty()).then(|| parts.join("\n"))
    }

    let (input, output) = match item["type"].as_str()? {
        "commandExecution" => (
            display(&item["command"]),
            display(&item["aggregatedOutput"]),
        ),
        "mcpToolCall" => {
            let result = &item["result"];
            let output = display(&item["error"]["message"])
                .or_else(|| content(&result["content"]))
                .or_else(|| display(&result["structuredContent"]));
            (display(&item["arguments"]), output)
        }
        "dynamicToolCall" => (display(&item["arguments"]), content(&item["contentItems"])),
        "functionCallOutput" => (None, content(&item["output"])),
        "collabAgentToolCall" => (display(&item["prompt"]), display(&item["agentsStates"])),
        "webSearch" => {
            let action = &item["action"];
            let input = match action["type"].as_str() {
                Some("openPage" | "findInPage") => display(action),
                _ => display(&action["queries"])
                    .or_else(|| display(&action["query"]))
                    .or_else(|| display(&item["query"])),
            };
            (input, display(&item["results"]))
        }
        "imageView" => (display(&item["path"]), None),
        "imageGeneration" => (
            display(&item["revisedPrompt"]),
            display(&item["failure"]).or_else(|| display(&item["savedPath"])),
        ),
        "fileChange" => {
            let changes = array(&item["changes"])
                .filter_map(|change| {
                    Some(format!(
                        "{}\n{}",
                        change["path"].as_str()?,
                        change["diff"].as_str()?
                    ))
                })
                .collect::<Vec<_>>()
                .join("\n\n");
            (Some(changes), display(&item["status"]))
        }
        _ => return None,
    };
    Some(json!({"details":{"input":input,"output":output}}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio_tungstenite::tungstenite::protocol::Role;

    fn request(method: &str) -> Request {
        Request {
            id: 1,
            method: method.into(),
            params: HashMap::from([
                ("threadId".into(), "t".into()),
                ("text".into(), "Follow up".into()),
                ("approvalPolicy".into(), "never".into()),
            ]),
        }
    }

    async fn respond(socket: &mut Socket, method: &str, result: Value) -> Value {
        let frame = socket.next().await.unwrap().unwrap();
        let call: Value = serde_json::from_slice(&frame.into_data()).unwrap();
        assert_eq!(call["method"], method);
        let reply = json!({"id":call["id"], "result":result});
        socket
            .send(Message::Text(reply.to_string().into()))
            .await
            .unwrap();
        call["params"].clone()
    }

    #[tokio::test]
    async fn tool_details_are_scoped_to_the_selected_thread_turn_and_item() {
        let (a, b) = UnixStream::pair().unwrap();
        let socket = Socket::from_raw_socket(a, Role::Client, None).await;
        let mut daemon = Socket::from_raw_socket(b, Role::Server, None).await;
        let (events, _) = mpsc::unbounded_channel();
        let phone = Phone {
            peer: DeviceId::of(&[1; 32]),
            events,
        };
        let server = tokio::spawn(async move {
            let first = respond(&mut daemon, "thread/items/list", json!({
                "data":[{"turnId":"other","item":{"type":"commandExecution","id":"call","command":"wrong"}}],
                "nextCursor":"older"
            })).await;
            assert_eq!(first["threadId"], "t");
            assert_eq!(first["turnId"], "turn");
            assert!(first["cursor"].is_null());
            let second = respond(
                &mut daemon,
                "thread/items/list",
                json!({
                    "data":[{"turnId":"turn","item":{"type":"commandExecution","id":"call",
                        "command":"printf hello","aggregatedOutput":"hello\n"}}]
                }),
            )
            .await;
            assert_eq!(second["cursor"], "older");
        });
        let mut session = Session::new(socket, &phone);
        session.visible.insert("t".into());
        session.current = Some("t".into());
        let mut read = request("tool/read");
        read.params.insert("itemId".into(), "turn/call".into());
        assert!(session.handle(&read).await.is_err());
        session.include_tools = true;
        session.current = Some("other".into());
        assert!(session.handle(&read).await.is_err());
        session.current = Some("t".into());
        assert_eq!(
            session.handle(&read).await.unwrap(),
            json!({"details":{"input":"printf hello","output":"hello\n"}})
        );
        server.await.unwrap();
    }

    #[test]
    fn oversized_output_returns_a_request_error_without_disconnect() {
        let (events, mut rx) = mpsc::unbounded_channel();
        let phone = Phone {
            peer: DeviceId::of(&[1; 32]),
            events,
        };
        let mut reply = json!({"id":4});
        reply["result"] = Value::String("x".repeat(MAX_RESPONSE));
        phone.json(&reply).unwrap();
        let Event::Local(LocalCommand::Plugin { body, .. }) = rx.try_recv().unwrap() else {
            panic!()
        };
        let response: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(response["id"], 4);
        assert!(response["error"]["message"].is_string());
        assert!(response.get("result").is_none());
    }

    #[test]
    fn tool_details_only_include_displayable_fields() {
        let mcp = tool_details(&json!({"type":"mcpToolCall","arguments":{"q":"test"},
            "result":{"content":[{"type":"text","text":"first"},{"type":"image","data":"private"},
                {"type":"text","text":"second"}],"_meta":{"private":true}}}))
        .unwrap();
        assert_eq!(mcp["details"]["output"], "first\nsecond");
        assert_eq!(
            serde_json::from_str::<Value>(mcp["details"]["input"].as_str().unwrap()).unwrap(),
            json!({"q":"test"})
        );
        assert!(!mcp.to_string().contains("private"));
        for (item, expected) in [
            (
                json!({"type":"mcpToolCall","error":{"message":"failed"}}),
                "failed",
            ),
            (
                json!({"type":"dynamicToolCall","contentItems":[{"type":"inputText","text":"reply"}]}),
                "reply",
            ),
            (json!({"type":"functionCallOutput","output":"done"}), "done"),
        ] {
            assert_eq!(tool_details(&item).unwrap()["details"]["output"], expected);
        }
        let search = tool_details(&json!({"type":"webSearch","action":{"type":"other"},
            "query":"q","results":["match"]}))
        .unwrap();
        assert_eq!(search["details"]["input"], "q");
        assert!(
            search["details"]["output"]
                .as_str()
                .unwrap()
                .contains("match")
        );
        assert!(tool_details(&json!({"type":"reasoning","text":"private"})).is_none());
    }

    #[tokio::test]
    async fn loaded_turn_keeps_phases_questions_and_safe_tool_details() {
        let (a, b) = UnixStream::pair().unwrap();
        let socket = Socket::from_raw_socket(a, Role::Client, None).await;
        let mut daemon = Socket::from_raw_socket(b, Role::Server, None).await;
        let (events, mut rx) = mpsc::unbounded_channel();
        let phone = Phone {
            peer: DeviceId::of(&[1; 32]),
            events,
        };
        let mut session = Session::new(socket, &phone);
        let server = tokio::spawn(async move {
            let active = json!({"id":"t","source":"cli","status":{"type":"active"}});
            respond(&mut daemon, "thread/loaded/list", json!({"data":["t"]})).await;
            respond(&mut daemon, "thread/list", json!({"data":[active]})).await;
            respond(&mut daemon, "thread/read", json!({"thread":active})).await;
            respond(&mut daemon, "thread/resume", json!({"thread":active})).await;
            respond(&mut daemon,"thread/turns/list",json!({"data":[{
                "id":"a","status":"inProgress","items":[
                    {"type":"agentMessage","id":"n","text":"Checking","phase":"commentary"},
                    {"type":"commandExecution","id":"c","status":"completed","command":"private",
                     "commandActions":[{"type":"read","path":"/private/test.rs"}],"aggregatedOutput":"private"},
                    {"type":"mcpToolCall","id":"m","status":"failed","tool":"fetch","arguments":"private","error":"private"},
                    {"type":"reasoning","id":"r","text":"private"},
                    {"type":"agentMessage","id":"q","phase":"final_answer","text":"Which?",
                     "questions":[{"title":"Which?","options":["A","B"]},{"title":"Why?"}]}
                ]
            }]})).await;
            respond(&mut daemon, "thread/read", json!({"thread":active})).await;
            let params = respond(&mut daemon, "turn/steer", json!({"turnId":"a"})).await;
            assert_eq!(
                params,
                json!({"threadId":"t","expectedTurnId":"a",
                "input":[{"type":"text","text":"Follow up","text_elements":[]}]})
            );
            respond(
                &mut daemon,
                "thread/read",
                json!({"thread":{"source":"cli","status":{"type":"idle"}}}),
            )
            .await;
        });
        let mut list = request("thread/list");
        list.params.insert("tools".into(), "1".into());
        session.handle(&list).await.unwrap();
        let page = session.handle(&request("thread/read")).await.unwrap();
        assert_eq!(page["turnId"], "a");
        let items = &page["messages"];
        assert_eq!(items.as_array().unwrap().len(), 4);
        assert_eq!(items[0]["phase"], "commentary");
        assert_eq!(items[1]["tool"]["kind"], "read");
        assert_eq!(items[1]["tool"]["hasDetails"], true);
        assert_eq!(items[1]["text"], "test.rs");
        assert_eq!(items[2]["tool"]["status"], "failed");
        assert_eq!(items[3]["phase"], "final_answer");
        assert_eq!(
            items[3]["questions"][0]["id"],
            r#"["request_user_input_async","q",0]"#
        );
        assert_eq!(items[3]["questions"][1]["options"], json!([]));
        assert!(!page.to_string().contains("private"));
        session
            .notify(
                &json!({"method":"item/started","params":{"threadId":"t","turnId":"a",
            "item":{"id":"s","type":"webSearch","query":"private"}}}),
            )
            .unwrap();
        let Event::Local(LocalCommand::Plugin { body, .. }) = rx.try_recv().unwrap() else {
            panic!()
        };
        let event: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(event["params"]["message"]["tool"]["status"], "inProgress");
        assert!(!event.to_string().contains("private"));
        let mut steer = request("turn/steer");
        steer.params.insert("expectedTurnId".into(), "a".into());
        session.handle(&steer).await.unwrap();
        assert!(matches!(
            session.handle(&steer).await,
            Err(Failure::Rejected(_))
        ));
        server.await.unwrap();
    }

    #[tokio::test]
    async fn answers_only_pending_nonsecret_input_for_the_open_thread() {
        let (a, b) = UnixStream::pair().unwrap();
        let socket = Socket::from_raw_socket(a, Role::Client, None).await;
        let mut daemon = Socket::from_raw_socket(b, Role::Server, None).await;
        let (events, mut rx) = mpsc::unbounded_channel();
        let phone = Phone {
            peer: DeviceId::of(&[1; 32]),
            events,
        };
        let mut session = Session::new(socket, &phone);
        session.current = Some("t".into());
        session.visible.insert("t".into());
        session.subscribed = true;
        let mut answer = request("question/answer");
        answer.params.insert("requestId".into(), "9".into());
        answer.params.insert("0".into(), "A".into());
        let mut params = json!({"threadId":"other","questions":[
            {"id":"pick","question":"Which?","options":[{"label":"A","description":"Example"}]},
            {"id":"detail","question":"Why?"}
        ]});
        session.ask(&json!(9), &params).unwrap();
        params["threadId"] = json!("t");
        params["questions"][1]["isSecret"] = json!(true);
        session.ask(&json!(9), &params).unwrap();
        assert!(rx.try_recv().is_err());
        assert!(session.handle(&answer).await.is_err());
        params["questions"][1]["isSecret"] = json!(false);
        let frame = json!({"id":9,"method":"item/tool/requestUserInput","params":params});
        daemon
            .send(Message::Text(frame.to_string().into()))
            .await
            .unwrap();
        session.next().await.unwrap();
        let Event::Local(LocalCommand::Plugin { body, .. }) = rx.try_recv().unwrap() else {
            panic!()
        };
        let event: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(
            event["params"]["prompt"]["questions"][0]["options"],
            json!(["A"])
        );
        assert!(session.handle(&answer).await.is_err());
        answer.params.insert("1".into(), "Custom".into());
        session.handle(&answer).await.unwrap();
        let reply = daemon.next().await.unwrap().unwrap();
        let reply: Value = serde_json::from_slice(&reply.into_data()).unwrap();
        assert_eq!(
            reply,
            json!({"id":9,"result":{"answers":{"pick":{"answers":["A"]},"detail":{"answers":["Custom"]}}}})
        );
        assert!(session.handle(&answer).await.is_err());
        session.ask(&json!(10), &params).unwrap();
        session.notify(&json!({"method":"serverRequest/resolved","params":{"threadId":"t","requestId":10}})).unwrap();
        answer.params.insert("requestId".into(), "10".into());
        assert!(session.handle(&answer).await.is_err());
    }

    #[tokio::test]
    async fn preview_is_read_only_and_followups_use_the_hosts_policy() {
        let (a, b) = UnixStream::pair().unwrap();
        let socket = Socket::from_raw_socket(a, Role::Client, None).await;
        let mut daemon = Socket::from_raw_socket(b, Role::Server, None).await;
        let (events, mut rx) = mpsc::unbounded_channel();
        let phone = Phone {
            peer: DeviceId::of(&[1; 32]),
            events,
        };
        let mut session = Session::new(socket, &phone);
        let server = tokio::spawn(async move {
            let recent = json!({"id":"t","source":"cli","status":{"type":"notLoaded"},
                "cwd":"/private/project","preview":"Test","updatedAt":1});
            let active = json!({"id":"t","source":"cli","status":{"type":"idle"}});
            respond(&mut daemon, "thread/loaded/list", json!({"data":[]})).await;
            respond(
                &mut daemon,
                "thread/list",
                json!({"data":[recent,{"id":"child","source":"cli","parentThreadId":"t"}]}),
            )
            .await;
            respond(&mut daemon, "thread/read", json!({"thread":recent})).await;
            respond(
                &mut daemon,
                "thread/turns/list",
                json!({"data":[{"id":"turn","items":[
                    {"type":"commandExecution","id":"cmd","command":"private"},
                    {"type":"agentMessage","id":"m","text":"Reply"}
                ]}]}),
            )
            .await;
            respond(&mut daemon, "thread/read", json!({"thread":recent})).await;
            let params = respond(&mut daemon, "thread/resume", json!({"thread":active})).await;
            assert_eq!(params, json!({"threadId":"t","excludeTurns":true}));
            respond(&mut daemon, "thread/turns/list", json!({"data":[]})).await;
            respond(
                &mut daemon,
                "thread/read",
                json!({"thread":{"source":"cli","status":{"type":"active"}}}),
            )
            .await;
            respond(&mut daemon, "thread/read", json!({"thread":active})).await;
            let params = respond(&mut daemon, "turn/start", json!({})).await;
            assert_eq!(
                params,
                json!({"threadId":"t","input":[{"type":"text","text":"Follow up","text_elements":[]}]})
            );
        });
        let list = session.handle(&request("thread/list")).await.unwrap();
        assert_eq!(list["threads"].as_array().unwrap().len(), 1);
        assert_eq!(list["threads"][0]["project"], "project");
        let page = session.handle(&request("thread/read")).await.unwrap();
        assert_eq!(
            page["messages"],
            json!([{"id":"turn/m","text":"Reply","user":false}])
        );
        assert!(!page.to_string().contains("private"));
        assert!(session.handle(&request("turn/start")).await.is_err());
        session.handle(&request("thread/resume")).await.unwrap();
        assert!(session.handle(&request("command/exec")).await.is_err());
        assert!(session.handle(&request("turn/start")).await.is_err());
        session.handle(&request("turn/start")).await.unwrap();
        server.await.unwrap();
        for id in ["other", "t"] {
            session
                .notify(&json!({"method":"item/agentMessage/delta","params":{
                    "threadId":id,"turnId":"tr","itemId":"i","delta":"Hi"
                }}))
                .unwrap();
        }
        let Event::Local(LocalCommand::Plugin { body, .. }) = rx.try_recv().unwrap() else {
            panic!()
        };
        let event: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(event["params"]["threadId"], "t");
        assert_eq!(event["params"]["itemId"], "tr/i");
        assert!(rx.try_recv().is_err());
    }
}

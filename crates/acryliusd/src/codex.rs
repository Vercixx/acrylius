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
        let bytes = value.to_string().into_bytes();
        if bytes.len() > MAX_RESPONSE {
            return Err(Failure::Offline);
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
                }
                Ok(event)
            }
            Some(Ok(Message::Ping(_) | Message::Pong(_))) => Ok(Value::Null),
            _ => Err(Failure::Offline),
        }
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
                }
                json!({"state":state})
            }
            _ if !self.subscribed || self.current.as_deref() != Some(id) => return Ok(()),
            "item/started" | "item/completed" => {
                let Some(item) = message(&p["turnId"], &p["item"]) else {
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
            "turn/started" | "turn/completed" => json!({"status":p["turn"]["status"]}),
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
            .flat_map(|turn| array(&turn["items"]).filter_map(|item| message(&turn["id"], item)))
            .collect();
        Ok(json!({"messages":messages,"cursor":page["nextCursor"]}))
    }

    async fn leave(&mut self) -> Result<(), Failure> {
        if self.subscribed {
            self.call("thread/unsubscribe", json!({"threadId":self.current}))
                .await?;
        }
        self.current = None;
        self.subscribed = false;
        Ok(())
    }

    async fn handle(&mut self, req: &Request) -> Result<Value, Failure> {
        let method = req.method.as_str();
        if method == "thread/list" {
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
            "turn/start" if selected && self.subscribed => {
                let text = req
                    .params
                    .get("text")
                    .filter(|s| !s.trim().is_empty() && s.len() <= 65536)
                    .ok_or(Failure::Rejected("Send between 1 and 65536 bytes of text."))?;
                let data = self.call("thread/read", params).await?;
                let t = &data["thread"];
                if !interactive(t)
                    || status(&t["status"]) != "idle"
                    || t["canAcceptDirectInput"] == false
                {
                    return Err(Failure::Rejected(
                        "Wait for this session to become available.",
                    ));
                }
                self.call(
                    "turn/start",
                    json!({"threadId":id,"input":[{"type":"text","text":text,"text_elements":[]}]}),
                )
                .await?;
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
    let project = thread["cwd"]
        .as_str()
        .and_then(|path| Path::new(path).file_name()?.to_str())
        .unwrap_or_default();
    json!({
        "id":thread["id"], "title":title, "project":project, "updatedAt":thread["updatedAt"],
        "state":status(&thread["status"]), "writable":thread["canAcceptDirectInput"] != false
    })
}

fn message(turn: &Value, item: &Value) -> Option<Value> {
    let id = format!("{}/{}", turn.as_str()?, item["id"].as_str()?);
    let (user, text) = match item["type"].as_str()? {
        "userMessage" => (
            true,
            array(&item["content"])
                .filter(|part| part["type"] == "text")
                .filter_map(|part| part["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        "agentMessage" => (false, item["text"].as_str()?.to_owned()),
        _ => return None,
    };
    Some(json!({"id":id,"user":user,"text":text}))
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

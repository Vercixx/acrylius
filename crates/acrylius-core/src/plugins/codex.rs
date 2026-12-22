use std::collections::HashMap;

use crate::plugin::{Cx, Plugin, PluginError, PluginManifest};
use crate::proto::envelope::Envelope;
use crate::proto::ids::DeviceId;
use crate::vocab::{EffectKind, UiEvent};

pub const CAP: &str = "org.acrylius.codex/1";
pub const MAX_RESPONSE: usize = 16 * 1024 * 1024;
const MAX_REQUEST: usize = 512 * 1024;
const CHUNK: usize = 12 * 1024;

static MANIFEST: PluginManifest = PluginManifest {
    id: "org.acrylius.codex",
    outgoing: &[CAP],
    incoming: &[CAP],
    requires: &[EffectKind::Codex],
};

#[derive(Default)]
pub struct CodexPlugin {
    allowed: Option<Vec<String>>,
    partial: HashMap<DeviceId, Vec<u8>>,
}

impl CodexPlugin {
    #[must_use]
    pub fn server(peers: Vec<String>) -> Self {
        Self {
            allowed: Some(peers),
            ..Self::default()
        }
    }

    fn serves(&self, cx: &Cx, peer: &DeviceId) -> bool {
        cx.serves(EffectKind::Codex)
            && self
                .allowed
                .as_ref()
                .is_some_and(|ids| ids.iter().any(|id| id == peer.as_str()))
    }
}

impl Plugin for CodexPlugin {
    fn manifest(&self) -> &'static PluginManifest {
        &MANIFEST
    }

    fn on_peer_connected(&mut self, cx: &mut Cx, peer: &DeviceId) {
        self.partial.remove(peer);
        if self.serves(cx, peer) {
            cx.send(peer, CAP, "avail", Vec::new());
        }
    }

    fn on_peer_disconnected(&mut self, _: &mut Cx, peer: &DeviceId) {
        self.partial.remove(peer);
    }

    fn on_message(
        &mut self,
        cx: &mut Cx,
        peer: &DeviceId,
        env: &Envelope<'_>,
    ) -> Result<(), PluginError> {
        let server = self.allowed.is_some();
        if server && !self.serves(cx, peer) {
            return Err(PluginError::NotAllowed);
        }
        let limit = if server { MAX_REQUEST } else { MAX_RESPONSE };
        let mut body = self.partial.remove(peer).unwrap_or_default();
        if env.body.len() > CHUNK || body.len() + env.body.len() > limit {
            return Err(PluginError::TooLarge);
        }
        let ty = match (server, env.ty) {
            (true, "open" | "close") | (false, "avail" | "offline") if env.body.is_empty() => {
                body.clear();
                env.ty
            }
            (_, "json") if body.is_empty() => {
                body.extend_from_slice(env.body);
                "json"
            }
            (_, "first" | "part")
                if (env.ty == "first") == body.is_empty() && env.body.len() == CHUNK =>
            {
                body.extend_from_slice(env.body);
                self.partial.insert(peer.clone(), body);
                return Ok(());
            }
            (_, "last") if !body.is_empty() && !env.body.is_empty() => {
                body.extend_from_slice(env.body);
                "json"
            }
            _ => return Err(PluginError::BadBody),
        };
        cx.ui(UiEvent::Plugin {
            peer: peer.clone(),
            cap: CAP.into(),
            ty: ty.into(),
            body,
        });
        Ok(())
    }

    fn on_local(
        &mut self,
        cx: &mut Cx,
        peer: &DeviceId,
        ty: &str,
        body: &[u8],
    ) -> Result<(), PluginError> {
        let server = self.allowed.is_some();
        if server && !self.serves(cx, peer) {
            return Err(PluginError::NotAllowed);
        }
        match (server, ty) {
            (true, "offline") | (false, "open" | "close") if body.is_empty() => {
                self.partial.remove(peer);
                cx.send(peer, CAP, ty, Vec::new());
            }
            (_, "json") if !body.is_empty() => {
                if body.len() > if server { MAX_RESPONSE } else { MAX_REQUEST } {
                    return Err(PluginError::TooLarge);
                }
                let last = (body.len() - 1) / CHUNK;
                for (i, chunk) in body.chunks(CHUNK).enumerate() {
                    let part = match (i, last) {
                        (0, 0) => "json",
                        (0, _) => "first",
                        _ if i == last => "last",
                        _ => "part",
                    };
                    cx.send(peer, CAP, part, chunk.to_vec());
                }
            }
            _ => return Err(PluginError::BadBody),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::plugin::harness::{envelope, run};

    #[test]
    fn only_listed_phones_can_open_or_exchange_data() {
        let phone = DeviceId::of(&[1; 32]);
        let other = DeviceId::of(&[2; 32]);
        let mut host = CodexPlugin::server(vec![phone.to_string()]);
        let actions = run(0, |cx| {
            host.on_peer_connected(cx, &phone);
            host.on_peer_connected(cx, &other);
            for ty in ["open", "json", "first"] {
                assert_eq!(
                    host.on_message(cx, &other, &envelope(1, CAP, ty, &[])),
                    Err(PluginError::NotAllowed)
                );
            }
            assert!(host.on_local(cx, &other, "json", b"private").is_err());
            assert!(
                host.on_message(cx, &phone, &envelope(2, CAP, "avail", &[]))
                    .is_err()
            );
        });
        assert_eq!(actions.sends.len(), 1);
        assert_eq!(actions.sends[0].peer, phone);
        assert!(actions.ui.is_empty());
    }

    #[test]
    fn chunks_are_bounded_and_do_not_cross_connections() {
        let peer = DeviceId::of(&[3; 32]);
        let mut host = CodexPlugin::server(vec![peer.to_string()]);
        let mut client = CodexPlugin::default();
        let data = vec![1; CHUNK * 3];
        let parts = run(0, |cx| {
            client.on_local(cx, &peer, "json", &data).unwrap();
            assert_eq!(
                client.on_local(cx, &peer, "json", &vec![0; MAX_REQUEST + 1]),
                Err(PluginError::TooLarge)
            );
        })
        .sends;
        assert_eq!(parts.len(), 3);
        let actions = run(0, |cx| {
            let frame = |i: usize| envelope(1, CAP, &parts[i].ty, &parts[i].body);
            host.on_message(cx, &peer, &frame(0)).unwrap();
            host.on_peer_disconnected(cx, &peer);
            assert!(host.on_message(cx, &peer, &frame(2)).is_err());
            for i in 0..3 {
                host.on_message(cx, &peer, &frame(i)).unwrap();
            }
        });
        assert!(
            matches!(&actions.ui[..], [UiEvent::Plugin { ty, body, .. }] if ty == "json" && body == &data)
        );
    }
}

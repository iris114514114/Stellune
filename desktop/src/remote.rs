//! WebRTC signaling and route reporting for already paired Tailscale peers.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{IpAddr, TcpStream};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use hmac::{Hmac, Mac};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::Sha256;
use tokio::net::UdpSocket;
use tokio::runtime::Runtime;
use tokio::sync::Semaphore;
use webrtc::api::{setting_engine::SettingEngine, APIBuilder};
use webrtc::peer_connection::{
    configuration::RTCConfiguration, peer_connection_state::RTCPeerConnectionState,
    sdp::session_description::RTCSessionDescription, RTCPeerConnection,
};
use webrtc::ice_transport::ice_server::RTCIceServer;
use webrtc::util::vnet::{interface::Interface, net::Net};

use crate::{app::App, config::parse_id, crypto, protocol};

const TIMEOUT: Duration = Duration::from_secs(5);
const ICE_GATHER_TIMEOUT: Duration = Duration::from_secs(3);
const ICE_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const ICE_RECONNECT_GRACE: Duration = Duration::from_secs(4);
const MAX_FRAME: u64 = 32 * 1024;
const CHANNEL: &str = "stellune-control";
const STUN: &str = "stun:stun.cloudflare.com:3478";
const AUTH_CONTEXT: &[u8] = b"stellune/remote/v1\0";
static PEERS: Semaphore = Semaphore::const_new(8);
static RUNTIME: OnceLock<Runtime> = OnceLock::new();

fn is_tailscale(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let [a, b, ..] = ip.octets();
            a == 100 && (64..128).contains(&b)
        }
        IpAddr::V6(ip) => ip.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Start {
    device_id: String,
    nonce: String,
}

#[derive(Deserialize)]
struct Signed {
    body: String,
    mac: String,
}

fn auth(key: &protocol::SessionKey, direction: u8, client: &[u8], server: &[u8], body: &str) -> Hmac<Sha256> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("valid HMAC key");
    mac.update(AUTH_CONTEXT);
    mac.update(&[direction]);
    mac.update(client);
    mac.update(server);
    mac.update(body.as_bytes());
    mac
}

fn send(stream: &mut TcpStream, value: &Value) -> Result<()> {
    serde_json::to_writer(&mut *stream, value)?;
    stream.write_all(b"\n")?;
    Ok(())
}

pub(crate) fn handle(first: Value, stream: &mut TcpStream, app: &App) -> Result<()> {
    let source = stream.peer_addr()?.ip();
    let preview = first["t"] == "stellune-preview";
    if !preview && !is_tailscale(source) {
        bail!("remote signaling requires a Tailscale address");
    }
    let permit = PEERS.try_acquire().context("too many remote connections")?;
    let start: Start = serde_json::from_value(first)?;
    let id = parse_id(&start.device_id).context("invalid device id")?;
    let (key, _) = app.lookup(&id).context("device is not paired")?;
    let client: [u8; 32] = STANDARD.decode(start.nonce)?.try_into()
        .map_err(|_| anyhow!("invalid client nonce"))?;
    let server = crypto::random_bytes::<32>();
    stream.set_read_timeout(Some(TIMEOUT))?;
    send(stream, &json!({ "nonce": STANDARD.encode(server) }))?;

    let mut line = String::new();
    BufReader::new(&mut *stream).take(MAX_FRAME).read_line(&mut line)?;
    if !line.ends_with('\n') {
        bail!("incomplete remote request");
    }
    let request: Signed = serde_json::from_str(&line)?;
    auth(&key, 1, &client, &server, &request.body)
        .verify_slice(&STANDARD.decode(request.mac)?)
        .map_err(|_| anyhow!("remote request authentication failed"))?;
    let request: Value = serde_json::from_str(&request.body)?;
    if preview {
        if request["kind"] != "preview" {
            bail!("unsupported preview request");
        }
        let profile = crate::screen_video::Profile::from_request(&request);
        return crate::screen_video::stream(stream, app, id, &key, client, server, profile);
    }

    let mut peer = None;
    let response = match request["kind"].as_str() {
        Some("offer") => {
            let offer = request["sdp"].as_str().context("missing SDP")?.to_owned();
            let rt = runtime()?;
            let (connection, answer) = rt.block_on(answer(offer, id, protocol::PORT))?;
            peer = Some(connection);
            json!({ "sdp": answer })
        }
        Some("route") => tailscale_route(source),
        _ => bail!("unsupported remote request"),
    };
    let body = response.to_string();
    let mac = auth(&key, 2, &client, &server, &body).finalize().into_bytes();
    let result = send(stream, &json!({ "body": body, "mac": STANDARD.encode(mac) }));
    if let Some(peer) = peer {
        runtime()?.spawn(async move {
            let _permit = permit;
            let mut deadline = tokio::time::Instant::now() + ICE_CONNECT_TIMEOUT;
            loop {
                let now = tokio::time::Instant::now();
                match peer.connection_state() {
                    RTCPeerConnectionState::Connected => deadline = now + ICE_RECONNECT_GRACE,
                    RTCPeerConnectionState::Failed | RTCPeerConnectionState::Closed => break,
                    _ if now >= deadline => break,
                    _ => {}
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            let _ = peer.close().await;
        });
    }
    result
}

fn runtime() -> Result<&'static Runtime> {
    if let Some(rt) = RUNTIME.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build()?;
    Ok(RUNTIME.get_or_init(|| rt))
}

fn direct_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => !is_tailscale(ip) && !v4.is_loopback() && !v4.is_link_local()
            && !v4.is_unspecified() && !v4.is_multicast(),
        // Only global unicast IPv6 can be routed between the two networks.
        IpAddr::V6(v6) => v6.octets()[0] & 0xe0 == 0x20,
    }
}

fn ice_interface(name: String, ip: IpAddr) -> Option<Interface> {
    if !direct_address(ip) {
        return None;
    }
    let addr = Interface::convert((ip, 0).into(), None).ok()?;
    Some(Interface::new(name, vec![addr]))
}

fn ice_settings() -> SettingEngine {
    let mut settings = SettingEngine::default();
    // webrtc-util 0.9 reads SOCKADDR_IN6 as native-endian words on Windows.
    // Supply byte-accurate addresses for each offer, retaining native UDP sockets.
    if let Ok(adapters) = if_addrs::get_if_addrs() {
        let interfaces: Vec<_> = adapters.into_iter()
            .filter_map(|adapter| ice_interface(adapter.name, adapter.addr.ip()))
            .collect();
        if !interfaces.is_empty() {
            settings.set_vnet(Some(Arc::new(Net::Ifs(interfaces))));
        }
    }
    settings.set_ip_filter(Box::new(|ip| {
        direct_address(ip) && std::net::UdpSocket::bind((ip, 0)).is_ok()
    }));
    settings
}

#[derive(Debug, Default)]
struct UdpCandidates {
    host_v4: usize,
    host_v6: usize,
    srflx_v4: usize,
    srflx_v6: usize,
}

fn udp_candidates(sdp: &str) -> UdpCandidates {
    let mut counts = UdpCandidates::default();
    for line in sdp.lines().filter(|line| line.starts_with("a=candidate:")) {
        let mut fields = line.split_ascii_whitespace();
        if !fields.nth(2).is_some_and(|s| s.eq_ignore_ascii_case("udp")) {
            continue;
        }
        let Some(ip) = fields.nth(1).and_then(|s| s.parse::<IpAddr>().ok()) else {
            continue;
        };
        if !direct_address(ip) {
            continue;
        }
        match (ip, fields.nth(2)) {
            (IpAddr::V4(_), Some("host")) => counts.host_v4 += 1,
            (IpAddr::V6(_), Some("host")) => counts.host_v6 += 1,
            (IpAddr::V4(_), Some("srflx")) => counts.srflx_v4 += 1,
            (IpAddr::V6(_), Some("srflx")) => counts.srflx_v6 += 1,
            _ => {}
        }
    }
    counts
}

async fn answer(offer: String, id: protocol::DeviceId, control_port: u16) -> Result<(Arc<RTCPeerConnection>, String)> {
    log::info!("ICE remote {:?}", udp_candidates(&offer));
    let api = APIBuilder::new().with_setting_engine(ice_settings()).build();
    let peer = Arc::new(api.new_peer_connection(RTCConfiguration {
        ice_servers: vec![RTCIceServer { urls: vec![STUN.to_owned()], ..Default::default() }],
        ..Default::default()
    }).await?);

    peer.on_data_channel(Box::new(move |channel| {
        Box::pin(async move {
            if channel.label() != CHANNEL {
                let _ = channel.close().await;
                return;
            }
            if let Ok(socket) = UdpSocket::bind("127.0.0.1:0").await {
                if socket.connect(("127.0.0.1", control_port)).await.is_err() {
                    let _ = channel.close().await;
                    return;
                }
                let socket = Arc::new(socket);
                let input = socket.clone();
                channel.on_message(Box::new(move |msg| {
                    let input = input.clone();
                    Box::pin(async move {
                        if !msg.is_string && protocol::peek_device_id(&msg.data) == Ok(id) {
                            let _ = input.send(&msg.data).await;
                        }
                    })
                }));
                let reply_channel = channel.clone();
                let replies = tokio::spawn(async move {
                    let mut buf = [0; protocol::MAX_PACKET_LEN];
                    while let Ok(Ok(n)) = tokio::time::timeout(Duration::from_secs(10), socket.recv(&mut buf)).await {
                        if reply_channel.send(&bytes::Bytes::copy_from_slice(&buf[..n])).await.is_err() {
                            break;
                        }
                    }
                    let _ = reply_channel.close().await;
                });
                channel.on_close(Box::new(move || {
                    replies.abort();
                    Box::pin(async {})
                }));
            } else {
                let _ = channel.close().await;
            }
        })
    }));

    let result = async {
        peer.set_remote_description(RTCSessionDescription::offer(offer)?).await?;
        let answer = peer.create_answer(None).await?;
        let mut gathered = peer.gathering_complete_promise().await;
        peer.set_local_description(answer).await?;
        let _ = tokio::time::timeout(ICE_GATHER_TIMEOUT, gathered.recv()).await;
        Ok::<_, anyhow::Error>(peer.local_description().await.context("missing local SDP")?.sdp)
    }.await;
    match result {
        Ok(sdp) => {
            log::info!("ICE local {:?}", udp_candidates(&sdp));
            Ok((peer, sdp))
        }
        Err(error) => {
            let _ = peer.close().await;
            Err(error)
        }
    }
}

fn tailscale_route(source: IpAddr) -> Value {
    use std::{os::windows::process::CommandExt, path::PathBuf, process::Command};
    let Some(program_files) = std::env::var_os("ProgramFiles") else {
        return json!({ "path": "unknown" });
    };
    let cli = PathBuf::from(program_files).join("Tailscale").join("tailscale.exe");
    let status = Command::new(cli).args(["status", "--json"])
        .creation_flags(0x0800_0000) // CREATE_NO_WINDOW
        .output().ok().filter(|out| out.status.success())
        .and_then(|out| serde_json::from_slice::<Value>(&out.stdout).ok());
    let ip = source.to_string();
    let Some(status) = status else { return json!({ "path": "unknown" }); };
    let Some(peer) = status["Peer"].as_object().and_then(|nodes| nodes.values().find(|node| {
        node["TailscaleIPs"].as_array().is_some_and(|addresses| {
            addresses.iter().any(|address| address.as_str() == Some(ip.as_str()))
        })
    })) else { return json!({ "path": "unknown" }); };
    if peer["CurAddr"].as_str().is_some_and(|address| !address.is_empty()) {
        json!({ "path": "direct" })
    } else if peer["PeerRelay"].as_str().is_some_and(|relay| !relay.is_empty()) {
        json!({ "path": "peer-relay" })
    } else if peer["Active"] == true {
        match peer["Relay"].as_str().filter(|region| !region.is_empty()) {
            Some(region) => json!({ "path": "derp", "region": region }),
            None => json!({ "path": "unknown" }),
        }
    } else {
        json!({ "path": "unknown" })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ice_keeps_ipv6_bytes_and_excludes_tunnel_and_link_local_addresses() {
        let ip: IpAddr = "2001:db8:102:304:506:708:90a:b0c".parse().unwrap();
        let iface = ice_interface("WLAN".into(), ip).unwrap();
        assert_eq!(iface.addrs()[0].addr(), ip);
        for addr in ["::1", "fe80::1", "fd7a:115c:a1e0::1", "100.64.0.1", "127.0.0.1"] {
            assert!(ice_interface("test".into(), addr.parse().unwrap()).is_none());
        }
        assert!(direct_address("192.168.1.5".parse().unwrap()));
    }

    #[test]
    fn counts_udp_candidates_by_family_without_tunnel_or_tcp() {
        let counts = udp_candidates(concat!(
            "a=candidate:1 1 UDP 123 2001:db8::1 55555 typ host\r\n",
            "a=candidate:2 1 udp 123 192.0.2.1 55555 typ srflx raddr 0.0.0.0 rport 0\r\n",
            "a=candidate:3 1 tcp 123 192.0.2.1 9 typ host\r\n",
            "a=candidate:4 1 udp 123 100.64.1.1 55555 typ host\r\n",
        ));
        assert_eq!((counts.host_v4, counts.host_v6), (0, 1));
        assert_eq!((counts.srflx_v4, counts.srflx_v6), (1, 0));
    }

    #[test]
    fn data_channel_preserves_encrypted_control_datagrams() {
        runtime().unwrap().block_on(async {
            let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let port = server.local_addr().unwrap().port();
            let id = [5; protocol::ID_LEN];
            let key = [9; protocol::KEY_LEN];
            let settings = ice_settings();
            let peer = APIBuilder::new().with_setting_engine(settings).build()
                .new_peer_connection(RTCConfiguration::default()).await.unwrap();
            let channel = peer.create_data_channel(CHANNEL, None).await.unwrap();
            let (ready, opened) = tokio::sync::oneshot::channel();
            channel.on_open(Box::new(move || {
                let _ = ready.send(());
                Box::pin(async {})
            }));
            let (reply, mut replies) = tokio::sync::mpsc::channel(1);
            channel.on_message(Box::new(move |msg| {
                let _ = reply.try_send(msg.data);
                Box::pin(async {})
            }));

            let mut gathered = peer.gathering_complete_promise().await;
            peer.set_local_description(peer.create_offer(None).await.unwrap()).await.unwrap();
            let _ = tokio::time::timeout(TIMEOUT, gathered.recv()).await.unwrap();
            let offer = peer.local_description().await.unwrap().sdp;
            let (answer_peer, sdp) = answer(offer, id, port).await.unwrap();
            peer.set_remote_description(RTCSessionDescription::answer(sdp).unwrap()).await.unwrap();
            tokio::time::timeout(TIMEOUT, opened).await.unwrap().unwrap();

            let plain = protocol::Plaintext { session: 1, seq: 1, msg: protocol::Message::Ping };
            let packet = protocol::seal(&id, &key, &plain, &crypto::random_bytes());
            channel.send(&bytes::Bytes::copy_from_slice(&packet)).await.unwrap();
            let mut buffer = [0; protocol::MAX_PACKET_LEN];
            let (n, addr) = tokio::time::timeout(TIMEOUT, server.recv_from(&mut buffer)).await.unwrap().unwrap();
            assert_eq!(protocol::open(&buffer[..n], &key).unwrap(), plain);
            server.send_to(&packet, addr).await.unwrap();
            assert_eq!(tokio::time::timeout(TIMEOUT, replies.recv()).await.unwrap().unwrap().as_ref(), &packet);
            // After either peer closes SCTP, the other may no longer be able
            // to send a stream reset. The round trip above is the assertion.
            let _ = peer.close().await;
            let _ = answer_peer.close().await;
        });
    }
}

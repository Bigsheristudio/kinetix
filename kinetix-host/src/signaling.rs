use std::fs;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::Result;
use mdns_sd::{ServiceDaemon, ServiceInfo};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tracing::{info, warn};

use crate::stream_engine::StreamEngine;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostIdentity {
    pub device_id: String,
    pub hostname: String,
    pub displays: Vec<String>,
}

impl HostIdentity {
    pub fn load_or_create(config_path: PathBuf) -> Result<Self> {
        if config_path.exists() {
            let raw = fs::read_to_string(&config_path)?;
            let existing: HostIdentity = serde_json::from_str(&raw)?;
            return Ok(existing);
        }

        let digits: String = uuid::Uuid::new_v4()
            .as_u128()
            .to_string()
            .chars()
            .filter(|c| c.is_ascii_digit())
            .take(9)
            .collect();

        let hostname = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Kinetix-PC".to_string());
        let identity = HostIdentity {
            device_id: format!("{:0>9}", digits),
            hostname,
            displays: vec!["DISPLAY1".to_string(), "DISPLAY2".to_string()],
        };

        if let Some(parent) = config_path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&config_path, serde_json::to_string_pretty(&identity)?)?;
        Ok(identity)
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SignalPacket {
    Hello { device_id: String, hostname: String },
    Offer { target_id: String, sdp: String },
    Answer { target_id: String, sdp: String },
    IceCandidate { target_id: String, candidate: String },
}

pub fn advertise_mdns(identity: &HostIdentity, port: u16) -> Result<ServiceDaemon> {
    let mdns = ServiceDaemon::new()?;
    let service_type = "_kinetix._tcp.local.";
    let instance_name = format!("kinetix-{}", identity.device_id);
    let properties = [
        ("id", identity.device_id.as_str()),
        ("host", identity.hostname.as_str()),
    ];

    let info = ServiceInfo::new(
        service_type,
        &instance_name,
        &format!("{}.local.", identity.hostname),
        "",
        port,
        &properties[..],
    )?;
    mdns.register(info)?;
    info!("Advertising mDNS service {} on port {}", instance_name, port);
    Ok(mdns)
}

pub async fn run_signaling_server(
    bind_addr: SocketAddr,
    identity: HostIdentity,
    engine: Arc<StreamEngine>,
) -> Result<()> {
    let listener = TcpListener::bind(bind_addr).await?;
    info!("Signaling handshake server listening on {}", bind_addr);

    loop {
        let (mut stream, peer) = listener.accept().await?;
        let id_clone = identity.device_id.clone();
        let host_clone = identity.hostname.clone();
        let engine_clone = Arc::clone(&engine);

        tokio::spawn(async move {
            let mut buf = vec![0u8; 128 * 1024];
            if let Ok(n) = stream.read(&mut buf).await {
                if n > 0 {
                    if let Ok(packet) = serde_json::from_slice::<SignalPacket>(&buf[..n]) {
                        let reply = match packet {
                            SignalPacket::Offer { target_id, sdp } => {
                                if target_id != id_clone {
                                    warn!("Offer target_id {} did not match host {}", target_id, id_clone);
                                }
                                match engine_clone.handle_remote_offer(sdp).await {
                                    Ok(answer_sdp) => SignalPacket::Answer {
                                        target_id: id_clone,
                                        sdp: answer_sdp,
                                    },
                                    Err(err) => {
                                        warn!("SDP offer handling failed: {err:#}");
                                        SignalPacket::Hello {
                                            device_id: id_clone,
                                            hostname: host_clone,
                                        }
                                    }
                                }
                            }
                            SignalPacket::IceCandidate { .. }
                            | SignalPacket::Hello { .. }
                            | SignalPacket::Answer { .. } => SignalPacket::Hello {
                                device_id: id_clone,
                                hostname: host_clone,
                            },
                        };

                        if let Ok(encoded) = serde_json::to_vec(&reply) {
                            let _ = stream.write_all(&encoded).await;
                        }
                    }
                }
            }
            let _ = peer;
        });
    }
}

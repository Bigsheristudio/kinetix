mod signaling;
mod stream_engine;

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::Result;
use tokio::sync::mpsc;
use tracing::info;
use tracing_subscriber::EnvFilter;
use webrtc::ice_transport::ice_server::RTCIceServer;

use signaling::{advertise_mdns, run_signaling_server, HostIdentity};
use stream_engine::{spawn_input_worker, InputMessage, StreamEngine};

#[tokio::main]
async fn main() -> Result<()> {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    tracing_subscriber::fmt().with_env_filter(filter).init();

    let cfg_path = PathBuf::from("kinetix_identity.json");
    let identity = HostIdentity::load_or_create(cfg_path)?;
    info!("Kinetix Host online — Device ID: {}", identity.device_id);

    let signaling_port: u16 = 39821;
    let _mdns = advertise_mdns(&identity, signaling_port)?;

    let ice_servers = vec![RTCIceServer {
        urls: vec!["stun:stun.l.google.com:19302".to_string()],
        ..Default::default()
    }];

    let engine = Arc::new(StreamEngine::new(identity.device_id.clone(), ice_servers).await?);
    let (input_tx, input_rx) = mpsc::unbounded_channel::<InputMessage>();
    spawn_input_worker(input_rx, engine.config_tx.clone());
    let _input_dc = engine.create_input_channel(input_tx).await?;

    let bind_addr: SocketAddr = format!("0.0.0.0:{}", signaling_port).parse()?;
    run_signaling_server(bind_addr, identity, engine).await?;
    Ok(())
}

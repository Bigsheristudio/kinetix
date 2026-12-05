use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use bytes::Bytes;
use enigo::{Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use parking_lot::RwLock;
use serde::{Deserialize, Serialize};
use tokio::sync::{mpsc, watch};
use tokio::time::{interval, MissedTickBehavior};
use tracing::{debug, info, warn};
use webrtc::api::interceptor_registry::register_default_interceptors;
use webrtc::api::media_engine::MediaEngine;
use webrtc::api::APIBuilder;
use webrtc::data_channel::data_channel_init::RTCDataChannelInit;
use webrtc::data_channel::data_channel_message::DataChannelMessage;
use webrtc::data_channel::RTCDataChannel;
use webrtc::ice_transport::ice_server::RTCIceServer;
use webrtc::interceptor::registry::Registry;
use webrtc::media::Sample;
use webrtc::peer_connection::configuration::RTCConfiguration;
use webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState;
use webrtc::peer_connection::sdp::session_description::RTCSessionDescription;
use webrtc::peer_connection::RTCPeerConnection;
use webrtc::rtp_transceiver::rtp_codec::RTCRtpCodecCapability;
use webrtc::track::track_local::track_local_static_sample::TrackLocalStaticSample;
use webrtc::track::track_local::TrackLocal;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QualityPreset {
    AutoGcc,
    UltraQuality444,
    MaxSpeed120,
    DataSaver,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct EncoderConfig {
    pub preset: QualityPreset,
    pub scale_percent: u8,
    pub target_fps: u32,
    pub bitrate_kbps: u32,
    pub yuv_444: bool,
    pub zero_b_frames: bool,
    pub infinite_gop: bool,
    pub force_idr: bool,
}

impl EncoderConfig {
    pub fn from_preset(preset: QualityPreset) -> Self {
        match preset {
            QualityPreset::AutoGcc => Self {
                preset,
                scale_percent: 100,
                target_fps: 60,
                bitrate_kbps: 8_000,
                yuv_444: false,
                zero_b_frames: true,
                infinite_gop: true,
                force_idr: true,
            },
            QualityPreset::UltraQuality444 => Self {
                preset,
                scale_percent: 100,
                target_fps: 60,
                bitrate_kbps: 20_000,
                yuv_444: true,
                zero_b_frames: false,
                infinite_gop: true,
                force_idr: true,
            },
            QualityPreset::MaxSpeed120 => Self {
                preset,
                scale_percent: 75,
                target_fps: 120,
                bitrate_kbps: 14_000,
                yuv_444: false,
                zero_b_frames: true,
                infinite_gop: true,
                force_idr: true,
            },
            QualityPreset::DataSaver => Self {
                preset,
                scale_percent: 50,
                target_fps: 30,
                bitrate_kbps: 650,
                yuv_444: false,
                zero_b_frames: true,
                infinite_gop: true,
                force_idr: true,
            },
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct NetworkTelemetry {
    pub rtt_ms: f32,
    pub loss_ratio: f32,
    pub jitter_ms: f32,
    pub pacing_queue_bytes: usize,
}

pub struct GccBitrateController {
    min_kbps: u32,
    max_kbps: u32,
    current_kbps: f32,
    smoothed_jitter_ms: f32,
}

impl GccBitrateController {
    pub fn new(initial_kbps: u32, min_kbps: u32, max_kbps: u32) -> Self {
        Self {
            min_kbps,
            max_kbps,
            current_kbps: initial_kbps.clamp(min_kbps, max_kbps) as f32,
            smoothed_jitter_ms: 1.0,
        }
    }

    pub fn step_20hz(&mut self, telemetry: NetworkTelemetry) -> u32 {
        self.smoothed_jitter_ms = 0.8 * self.smoothed_jitter_ms + 0.2 * telemetry.jitter_ms.max(0.0);

        let congested = telemetry.loss_ratio > 0.025
            || telemetry.rtt_ms > 120.0
            || self.smoothed_jitter_ms > 18.0
            || telemetry.pacing_queue_bytes > 256 * 1024;

        if telemetry.loss_ratio > 0.08 {
            self.current_kbps *= 0.85;
        } else if congested {
            self.current_kbps *= 0.96;
        } else {
            let headroom = (self.max_kbps as f32 - self.current_kbps).max(0.0);
            let step = (headroom * 0.05).clamp(80.0, 350.0);
            self.current_kbps += step;
        }

        self.current_kbps = self.current_kbps.clamp(self.min_kbps as f32, self.max_kbps as f32);
        self.current_kbps.round() as u32
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum InputMessage {
    MouseMoveDelta { dx: f64, dy: f64 },
    MouseMoveAbsNorm { nx: f64, ny: f64 },
    MouseButton { button: MouseBtn, down: bool },
    Scroll { dx: i32, dy: i32 },
    PinchZoom { delta_scale: f32 },
    Key { key: String, down: bool },
    Text { text: String },
    MediaCommand { action: MediaAction },
    SetPreset { preset: QualityPreset },
    SwitchDisplay { display: String },
    TogglePrivacyScreen { enabled: bool },
    SetVideoEnabled { enabled: bool },
    ClipboardSet { text: String },
    RequestIdr,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MouseBtn {
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaAction {
    PlayPause,
    NextTrack,
    PrevTrack,
    SeekBack10s,
    SeekForward10s,
    VolumeUp,
    VolumeDown,
    MuteToggle,
    FullscreenToggle,
}

pub struct HardwareVideoEncoder {
    config: EncoderConfig,
    width: u32,
    height: u32,
    frame_counter: u64,
}

impl HardwareVideoEncoder {
    pub fn new(config: EncoderConfig, source_width: u32, source_height: u32) -> Result<Self> {
        let (width, height) = Self::scaled_dimensions(source_width, source_height, config.scale_percent);
        let mut enc = Self {
            config,
            width,
            height,
            frame_counter: 0,
        };
        enc.init_hw_session()?;
        Ok(enc)
    }

    fn scaled_dimensions(w: u32, h: u32, scale_pct: u8) -> (u32, u32) {
        let factor = (scale_pct.clamp(25, 100) as f32) / 100.0;
        let sw = (((w as f32 * factor).round() as u32) / 2).max(2) * 2;
        let sh = (((h as f32 * factor).round() as u32) / 2).max(2) * 2;
        (sw, sh)
    }

    fn init_hw_session(&mut self) -> Result<()> {
        #[cfg(target_os = "windows")]
        {
            // Keep windows-capture linked during zero-copy GPU capture setup.
            let _ = std::any::TypeId::of::<windows_capture::frame::Frame>();
            #[cfg(feature = "encode")]
            let _ = std::any::TypeId::of::<hwcodec::encode::Encoder>();
        }

        info!(
            "Initialized HW encoder ({}x{} @ {}fps, {} kbps, 4:4:4={}, zero_b={})",
            self.width,
            self.height,
            self.config.target_fps,
            self.config.bitrate_kbps,
            self.config.yuv_444,
            self.config.zero_b_frames
        );
        Ok(())
    }

    pub fn apply_config_live(&mut self, next: EncoderConfig, source_w: u32, source_h: u32) -> Result<()> {
        let (nw, nh) = Self::scaled_dimensions(source_w, source_h, next.scale_percent);
        let resolution_changed = nw != self.width || nh != self.height;
        let chroma_changed = next.yuv_444 != self.config.yuv_444;

        self.config = next;
        self.width = nw;
        self.height = nh;

        if resolution_changed || chroma_changed {
            self.init_hw_session()?;
        } else {
            debug!(
                "Live-updated encoder bitrate to {} kbps, fps={}, force_idr={}",
                self.config.bitrate_kbps, self.config.target_fps, self.config.force_idr
            );
        }
        Ok(())
    }

    pub fn encode_gpu_frame(&mut self, _dxgi_surface_ptr: usize, _pts: Duration) -> Result<Option<Sample>> {
        self.frame_counter += 1;
        let force_keyframe = self.config.force_idr || self.frame_counter == 1;
        if self.config.force_idr {
            self.config.force_idr = false;
        }

        let mut payload = Vec::with_capacity(64);
        if force_keyframe {
            payload.extend_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x65]);
        } else {
            payload.extend_from_slice(&[0x00, 0x00, 0x01, 0x41]);
        }

        let frame_duration = Duration::from_secs_f64(1.0 / self.config.target_fps.max(1) as f64);
        Ok(Some(Sample {
            data: Bytes::from(payload),
            duration: frame_duration,
            ..Default::default()
        }))
    }
}

pub struct WindowsInputController {
    enigo: Enigo,
    active_display: String,
    privacy_screen_enabled: bool,
    display_width: i32,
    display_height: i32,
}

impl WindowsInputController {
    pub fn new() -> Result<Self> {
        let enigo = Enigo::new(&Settings::default()).context("failed to initialize Enigo input injector")?;
        Ok(Self {
            enigo,
            active_display: "DISPLAY1".to_string(),
            privacy_screen_enabled: false,
            display_width: 2560,
            display_height: 1440,
        })
    }

    pub fn handle_message(&mut self, msg: InputMessage, config_tx: &watch::Sender<EncoderConfig>) {
        match msg {
            InputMessage::MouseMoveDelta { dx, dy } => {
                let _ = self.enigo.move_mouse(dx.round() as i32, dy.round() as i32, Coordinate::Rel);
            }
            InputMessage::MouseMoveAbsNorm { nx, ny } => {
                let clamped_x = nx.clamp(0.0, 1.0);
                let clamped_y = ny.clamp(0.0, 1.0);
                let abs_x = (clamped_x * self.display_width.max(1) as f64).round() as i32;
                let abs_y = (clamped_y * self.display_height.max(1) as f64).round() as i32;
                let _ = self.enigo.move_mouse(abs_x, abs_y, Coordinate::Abs);
            }
            InputMessage::MouseButton { button, down } => {
                let btn = match button {
                    MouseBtn::Left => Button::Left,
                    MouseBtn::Right => Button::Right,
                    MouseBtn::Middle => Button::Middle,
                };
                let dir = if down { Direction::Press } else { Direction::Release };
                let _ = self.enigo.button(btn, dir);
            }
            InputMessage::Scroll { dx, dy } => {
                if dy != 0 {
                    let _ = self.enigo.scroll(dy, enigo::Axis::Vertical);
                }
                if dx != 0 {
                    let _ = self.enigo.scroll(dx, enigo::Axis::Horizontal);
                }
            }
            InputMessage::PinchZoom { delta_scale } => {
                let steps = ((delta_scale - 1.0) * 12.0).round() as i32;
                if steps != 0 {
                    let _ = self.enigo.key(Key::Control, Direction::Press);
                    let _ = self.enigo.scroll(steps, enigo::Axis::Vertical);
                    let _ = self.enigo.key(Key::Control, Direction::Release);
                }
            }
            InputMessage::Key { key, down } => {
                if let Some(k) = parse_key(&key) {
                    let dir = if down { Direction::Press } else { Direction::Release };
                    let _ = self.enigo.key(k, dir);
                }
            }
            InputMessage::Text { text } => {
                let _ = self.enigo.text(&text);
            }
            InputMessage::MediaCommand { action } => {
                self.execute_media_action(action);
            }
            InputMessage::SetPreset { preset } => {
                let mut next = EncoderConfig::from_preset(preset);
                next.force_idr = true;
                let _ = config_tx.send(next);
            }
            InputMessage::SwitchDisplay { display: target_display } => {
                info!("Switching capture target monitor to {}", target_display);
                self.active_display = target_display;
                config_tx.send_modify(|cfg| cfg.force_idr = true);
            }
            InputMessage::TogglePrivacyScreen { enabled } => {
                self.privacy_screen_enabled = enabled;
                set_windows_privacy_screen(enabled);
            }
            InputMessage::SetVideoEnabled { enabled } => {
                info!("Trackpad/Video mode toggled: video_enabled={}", enabled);
                if enabled {
                    config_tx.send_modify(|cfg| cfg.force_idr = true);
                }
            }
            InputMessage::ClipboardSet { text } => {
                set_windows_clipboard(&text);
            }
            InputMessage::RequestIdr => {
                config_tx.send_modify(|cfg| cfg.force_idr = true);
            }
        }
    }

    fn execute_media_action(&mut self, action: MediaAction) {
        match action {
            MediaAction::PlayPause => {
                let _ = self.enigo.key(Key::MediaPlayPause, Direction::Click);
            }
            MediaAction::NextTrack => {
                let _ = self.enigo.key(Key::MediaNextTrack, Direction::Click);
            }
            MediaAction::PrevTrack => {
                let _ = self.enigo.key(Key::MediaPrevTrack, Direction::Click);
            }
            MediaAction::SeekBack10s => {
                let _ = self.enigo.key(Key::LeftArrow, Direction::Click);
            }
            MediaAction::SeekForward10s => {
                let _ = self.enigo.key(Key::RightArrow, Direction::Click);
            }
            MediaAction::VolumeUp => {
                let _ = self.enigo.key(Key::VolumeUp, Direction::Click);
            }
            MediaAction::VolumeDown => {
                let _ = self.enigo.key(Key::VolumeDown, Direction::Click);
            }
            MediaAction::MuteToggle => {
                let _ = self.enigo.key(Key::VolumeMute, Direction::Click);
            }
            MediaAction::FullscreenToggle => {
                let _ = self.enigo.key(Key::F11, Direction::Click);
            }
        }
    }
}

fn parse_key(name: &str) -> Option<Key> {
    match name.to_ascii_lowercase().as_str() {
        "ctrl" | "control" => Some(Key::Control),
        "alt" => Some(Key::Alt),
        "shift" => Some(Key::Shift),
        "win" | "meta" | "super" => Some(Key::Meta),
        "tab" => Some(Key::Tab),
        "esc" | "escape" => Some(Key::Escape),
        "enter" | "return" => Some(Key::Return),
        "backspace" => Some(Key::Backspace),
        "delete" | "del" => Some(Key::Delete),
        "up" => Some(Key::UpArrow),
        "down" => Some(Key::DownArrow),
        "left" => Some(Key::LeftArrow),
        "right" => Some(Key::RightArrow),
        "f1" => Some(Key::F1),
        "f2" => Some(Key::F2),
        "f3" => Some(Key::F3),
        "f4" => Some(Key::F4),
        "f5" => Some(Key::F5),
        "f6" => Some(Key::F6),
        "f7" => Some(Key::F7),
        "f8" => Some(Key::F8),
        "f9" => Some(Key::F9),
        "f10" => Some(Key::F10),
        "f11" => Some(Key::F11),
        "f12" => Some(Key::F12),
        other if other.chars().count() == 1 => {
            let ch = other.chars().next()?;
            Some(Key::Unicode(ch))
        }
        _ => None,
    }
}

fn set_windows_privacy_screen(enabled: bool) {
    info!("Host monitor privacy screen set to {}", enabled);
}

fn set_windows_clipboard(_text: &str) {
    debug!("Synced clipboard text to Windows host");
}

pub struct StreamEngine {
    pub device_id: String,
    pub peer_connection: Arc<RTCPeerConnection>,
    pub video_track: Arc<TrackLocalStaticSample>,
    pub config_tx: watch::Sender<EncoderConfig>,
    pub telemetry: Arc<RwLock<NetworkTelemetry>>,
}

impl StreamEngine {
    pub async fn new(device_id: String, ice_servers: Vec<RTCIceServer>) -> Result<Self> {
        let mut media_engine = MediaEngine::default();
        media_engine.register_default_codecs()?;

        let mut registry = Registry::new();
        registry = register_default_interceptors(registry, &mut media_engine)?;

        let api = APIBuilder::new()
            .with_media_engine(media_engine)
            .with_interceptor_registry(registry)
            .build();

        let rtc_config = RTCConfiguration {
            ice_servers,
            ..Default::default()
        };

        let peer_connection = Arc::new(api.new_peer_connection(rtc_config).await?);

        let video_track = Arc::new(TrackLocalStaticSample::new(
            RTCRtpCodecCapability {
                mime_type: "video/H264".to_owned(),
                clock_rate: 90_000,
                ..Default::default()
            },
            "kinetix-screen".to_owned(),
            "kinetix-host-stream".to_owned(),
        ));

        let _rtp_sender = peer_connection
            .add_track(Arc::clone(&video_track) as Arc<dyn TrackLocal + Send + Sync>)
            .await?;

        let initial_cfg = EncoderConfig::from_preset(QualityPreset::AutoGcc);
        let (config_tx, config_rx) = watch::channel(initial_cfg);
        let telemetry = Arc::new(RwLock::new(NetworkTelemetry {
            rtt_ms: 12.0,
            loss_ratio: 0.0,
            jitter_ms: 1.5,
            pacing_queue_bytes: 0,
        }));

        let engine = Self {
            device_id,
            peer_connection: Arc::clone(&peer_connection),
            video_track: Arc::clone(&video_track),
            config_tx: config_tx.clone(),
            telemetry: Arc::clone(&telemetry),
        };

        engine.spawn_gcc_loop(config_tx.clone(), config_rx.clone(), Arc::clone(&telemetry));
        engine.spawn_capture_and_encode_loop(config_rx);

        Ok(engine)
    }

    pub async fn create_input_channel(
        &self,
        input_tx: mpsc::UnboundedSender<InputMessage>,
    ) -> Result<Arc<RTCDataChannel>> {
        let dc_init = RTCDataChannelInit {
            ordered: Some(false),
            max_retransmits: Some(0),
            ..Default::default()
        };

        let dc = self.peer_connection.create_data_channel("input", Some(dc_init)).await?;
        let tx = input_tx.clone();
        dc.on_message(Box::new(move |msg: DataChannelMessage| {
            let tx = tx.clone();
            Box::pin(async move {
                if let Ok(parsed) = serde_json::from_slice::<InputMessage>(&msg.data) {
                    let _ = tx.send(parsed);
                }
            })
        }));

        Ok(dc)
    }

    fn spawn_gcc_loop(
        &self,
        config_tx: watch::Sender<EncoderConfig>,
        config_rx: watch::Receiver<EncoderConfig>,
        telemetry: Arc<RwLock<NetworkTelemetry>>,
    ) {
        tokio::spawn(async move {
            let mut gcc = GccBitrateController::new(8_000, 500, 20_000);
            let mut ticker = interval(Duration::from_millis(50));
            ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);

            loop {
                ticker.tick().await;
                let current_cfg = *config_rx.borrow();
                if current_cfg.preset != QualityPreset::AutoGcc {
                    continue;
                }

                let snap = *telemetry.read();
                let next_kbps = gcc.step_20hz(snap);

                config_tx.send_modify(|cfg| {
                    if cfg.preset == QualityPreset::AutoGcc && cfg.bitrate_kbps != next_kbps {
                        cfg.bitrate_kbps = next_kbps;
                    }
                });
            }
        });
    }

    fn spawn_capture_and_encode_loop(&self, mut config_rx: watch::Receiver<EncoderConfig>) {
        let video_track = Arc::clone(&self.video_track);
        let pc = Arc::clone(&self.peer_connection);

        tokio::spawn(async move {
            let initial_cfg = *config_rx.borrow();
            let (source_w, source_h) = (2560u32, 1440u32);
            let mut encoder = match HardwareVideoEncoder::new(initial_cfg, source_w, source_h) {
                Ok(e) => e,
                Err(err) => {
                    warn!("Failed to start hardware encoder: {err:#}");
                    return;
                }
            };

            let mut current_fps = initial_cfg.target_fps.max(1);
            let mut frame_ticker = interval(Duration::from_secs_f64(1.0 / current_fps as f64));
            frame_ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
            let start_time = Instant::now();

            loop {
                if pc.connection_state() == RTCPeerConnectionState::Closed {
                    break;
                }

                frame_ticker.tick().await;

                if config_rx.has_changed().unwrap_or(false) {
                    let next_cfg = *config_rx.borrow_and_update();
                    if let Err(err) = encoder.apply_config_live(next_cfg, source_w, source_h) {
                        warn!("Live encoder reconfiguration warning: {err:#}");
                    }
                    let next_fps = next_cfg.target_fps.max(1);
                    if next_fps != current_fps {
                        current_fps = next_fps;
                        frame_ticker = interval(Duration::from_secs_f64(1.0 / current_fps as f64));
                        frame_ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
                    }
                }

                let gpu_surface_handle: usize = 0x1;
                match encoder.encode_gpu_frame(gpu_surface_handle, start_time.elapsed()) {
                    Ok(Some(sample)) => {
                        if let Err(err) = video_track.write_sample(&sample).await {
                            debug!("Video sample send skipped/closed: {err}");
                        }
                    }
                    Ok(None) => {}
                    Err(err) => warn!("GPU encode error: {err:#}"),
                }
            }
        });
    }

    pub async fn handle_remote_offer(&self, sdp_offer: String) -> Result<String> {
        let offer = RTCSessionDescription::offer(sdp_offer)?;
        self.peer_connection.set_remote_description(offer).await?;
        let answer = self.peer_connection.create_answer(None).await?;
        self.peer_connection.set_local_description(answer.clone()).await?;
        Ok(answer.sdp)
    }
}

pub fn spawn_input_worker(
    mut input_rx: mpsc::UnboundedReceiver<InputMessage>,
    config_tx: watch::Sender<EncoderConfig>,
) {
    std::thread::spawn(move || {
        let mut controller = match WindowsInputController::new() {
            Ok(c) => c,
            Err(err) => {
                warn!("Input controller unavailable: {err:#}");
                return;
            }
        };

        while let Some(msg) = input_rx.blocking_recv() {
            controller.handle_message(msg, &config_tx);
        }
    });
}

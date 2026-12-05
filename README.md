# Kinetix

Zero-copy GPU screen streaming, precision remote trackpad, portable media deck, and multi-PC screen-mirroring workspace for Windows (Rust + Tokio) and Android (Flutter + `flutter_webrtc`).

![Kinetix App Icon](assets/brand/kinetix_app_icon_1024.png)

## Quick Start

### Windows Host
```bash
cd kinetix-host
cargo run --release
```

### Android App
```bash
cd kinetix_mobile
flutter create --platforms=android .
flutter pub get
flutter analyze
flutter run
```

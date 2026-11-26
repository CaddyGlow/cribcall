# CribCall

Local-only baby monitor using mTLS HTTP+WebSocket control channels and WebRTC for media. Supports Android and Linux with audio capture, sound detection, and push notifications. See `SPEC.md` for the full product and protocol specification.

## Listen on the same Wi-Fi

1. Open CribCall on the device in the room. Select **Monitor**, enable monitoring, and allow microphone access.
2. Open **Viewer** on the other device. Tap **Pair** beside the room device, compare the six digits on both screens, and confirm on both devices.
3. Tap **Listen** to hear the room, or **Watch video** to see and hear it. For the first video call, open CribCall on the room phone and allow camera access when Android asks. Point its rear camera toward the room.
4. While watching, tap **Switch camera** to change the room camera if the monitor has another one. On supported Android monitors, tap **Both cameras** for simultaneous front and rear views with one audio feed. **Stop listening** or **Stop video** ends the stream and keeps the devices paired.

Either role can run on Android or Linux desktop. Pairing is remembered for the next session. Android viewers can also scan the code under **Show pairing QR**. Linux viewers can paste the details copied from the same screen.

## Features

### Current Implementation
- **Dual-role architecture**: Monitor (baby's room) and Listener (parent's device) on the same LAN
- **Sound detection**: RMS-based noise detection with configurable threshold, min-duration, and cooldown
- **Noise events**: Delivered via WebSocket (primary) with FCM fallback for backgrounded listeners
- **Secure pairing**: QR code scanning or numeric comparison (P-256 ECDH) with certificate pinning
- **mTLS control channel**: Mutual TLS with SHA-256 fingerprint validation
- **mDNS discovery**: Automatic monitor discovery on local network
- **Audio capture**: Platform-specific implementations (Android AudioRecord, Linux PipeWire/PulseAudio)
- **WebRTC signaling**: Offer/answer/ICE exchange over control channel
- **Live video**: One-tap camera viewing and switching, with a 640 × 480 capture target at 15 frames per second and WebRTC congestion control.
- **Push notifications**: Firebase Cloud Messaging for offline noise alerts
- **Background operation**: Android foreground services for continuous monitoring
- **Per-listener settings**: Individual noise thresholds and cooldowns per subscription

### Planned
- iOS platform

## Getting Started

### Development Environment

**Nix (recommended)**:
```bash
nix develop   # or: direnv allow
```

The Nix shell includes:
- Flutter SDK and Dart
- Android SDK (28-36), NDK, build tools
- Rust toolchain (via rustup)
- PulseAudio/PipeWire, GTK3, OpenGL for Linux desktop
- Google Cloud SDK for Firebase operations

**Manual setup**:
- Flutter 3.10+
- Android SDK with NDK
- For Linux: libsecret, gtk3, alsa-lib, pulseaudio

### Build Commands
```bash
flutter pub get       # Install dependencies
flutter analyze       # Lint Dart code
flutter test          # Run unit/widget tests
flutter run -d linux  # Run on Linux desktop
flutter run -d android  # Run on connected Android device
```

### Optional Firebase push notifications
Local pairing and listening work without Firebase. To enable push notifications, configure your Firebase project:
```bash
cp android/app/google-services.json.example android/app/google-services.json
# Edit with your Firebase project credentials
```

### Testing Audio (Linux)
```bash
./scripts/setup-virtual-mic.sh  # Create virtual microphone for testing
```

## Architecture

### Directory Structure
```
lib/
  src/
    control/       # mTLS WebSocket/HTTP control channel
    discovery/     # mDNS service discovery
    fcm/           # Firebase Cloud Messaging
    features/      # UI pages (landing, listener, monitor)
    identity/      # P-256 keys, X.509 certs, secure storage
    notifications/ # Local notification handling
    pairing/       # PAKE engine, QR parsing, PIN flow
    sound/         # Audio capture, sound detection
    state/         # Riverpod providers and controllers
    storage/       # Persistent settings repositories
    webrtc/        # WebRTC session management
android/
  app/src/main/kotlin/com/cribcall/cribcall/
    MainActivity.kt           # Platform channel hub
    AudioCaptureService.kt    # Foreground service for mic
    MonitorService.kt         # mTLS WebSocket server
    MonitorTlsManager.kt      # TLS/certificate handling
    ControlWebSocketServer.kt # WebSocket protocol
    ControlMessageCodec.kt    # Length-prefixed JSON framing
```

### Key Technologies
- **State management**: Riverpod (async notifiers, providers)
- **Routing**: GoRouter with shell routes
- **Cryptography**: P-256 ECDSA, HMAC-SHA256, canonical JSON (RFC 8785)
- **Networking**: dart:io HttpClient/WebSocket, Android NSD/NsdManager
- **Audio**: Android AudioRecord, Linux PipeWire (pw-record subprocess)

### Control Channel
- Monitor hosts mTLS WebSocket server on configurable port (default 48080)
- Listener connects with client certificate; fingerprint must be in trusted list
- Messages are 4-byte length-prefixed JSON (big-endian)
- Canonical JSON (RFC 8785) for HMAC'd payloads
- HTTP endpoints: `/health`, `/noise/subscribe`, `/noise/unsubscribe`, `/unpair`

### Security Model
- Self-signed P-256 certificates with SHA-256 fingerprints
- Certificate pinning from QR/mDNS before any connection
- mTLS for all post-pairing control traffic
- HMAC-SHA256 auth tags on pairing transcripts
- No cloud backend; all data stays on LAN

## Contributing
- Read `SPEC.md` for protocol requirements and `AGENTS.md` for coding guidelines
- Keep commits small with imperative mood messages (e.g., "feat: add noise cooldown")
- Write tests for new logic; update fixtures when schemas change
- Update `CHANGELOG.md` with task reference and description
- Never commit keys/certs; use runtime generation

## License
MIT - see `LICENSE`.

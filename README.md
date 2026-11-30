# CribCall

Local-only baby monitor using mTLS HTTP+WebSocket control channels and WebRTC for media. iPhone, Android and Linux devices can act as the room monitor or the viewer. macOS devices can act as viewers. See `SPEC.md` for the full product and protocol specification.

## Listen on the same Wi-Fi

1. Open CribCall on the device in the room. Select **Monitor**, enable monitoring, and allow microphone access.
2. Open **Viewer** on the other device. Tap **Pair** beside the room device, compare the six digits on both screens, and confirm on both devices.
3. Tap **Listen** to hear the room, or **Watch video** to see and hear it. For the first video call, open CribCall on the room phone and allow camera access when prompted. Point its rear camera toward the room.
4. While watching, tap **Switch camera** to change the room camera if the monitor has another one. On monitors with simultaneous front and rear camera support, tap **Both cameras** for simultaneous front and rear views with one audio feed. **Stop listening** or **Stop video** ends the stream and keeps the devices paired.

Pairing is remembered for the next session. iPhone and Android viewers can also scan the code under **Show pairing QR**. Linux and macOS viewers can paste the details copied from the same screen.

After pairing two or more room phones, tap **Listen to all** to hear them together, or **All cameras** to hear them while watching. Tap the speaker beside a room to mute or unmute it. **Visible monitors** lets you choose which rooms to connect to.

On an Android viewer, tap **French captions** while listening or watching to transcribe speech from the monitor’s live PCM feed. Captions work with playback muted. The viewer runs the bundled French speech model offline and clears the text when you turn captions off or leave the session.

## macOS viewer

On a Mac with Flutter, Xcode, and CocoaPods, run `flutter pub get` and
`flutter build macos --release`. Open `build/macos/Build/Products/Release/CribCall.app`.
Allow local network access to discover monitors. Choose **Pair** on a nearby
monitor, or paste the details from its pairing QR. Keep the viewer open to
receive noise alerts over its local connection.

## Features

### Current Implementation
- **Dual-role architecture**: Monitor (baby's room) and Listener (parent's device) on the same LAN
- **Sound detection**: RMS-based noise detection with configurable threshold, min-duration, and cooldown
- **Noise events**: Delivered via WebSocket (primary) with FCM fallback for backgrounded listeners
- **Secure pairing**: QR code scanning or numeric comparison (P-256 ECDH) with certificate pinning
- **mTLS control channel**: Mutual TLS with SHA-256 fingerprint validation
- **mDNS discovery**: Automatic monitor discovery on local network
- **Audio capture**: Platform-specific implementations (iOS AVAudioEngine, Android AudioRecord, Linux PipeWire/PulseAudio)
- **WebRTC signaling**: Offer/answer/ICE exchange over control channel
- Open or switch cameras with one tap. In Auto, single-camera live video targets 1280 × 720 at 15 frames per second. Open Video settings on a live Android camera to choose a supported fixed resolution. The resolution in the upper-left corner shows the frame size the viewer receives as WebRTC adapts to the connection.
- **Push notifications**: Firebase Cloud Messaging for offline noise alerts
- **Background operation**: Android foreground services for continuous monitoring
- **Per-listener settings**: Individual noise thresholds and cooldowns per subscription

### Using an iPhone

Allow **Local Network** for discovery and pairing. An iPhone monitor needs microphone access for sound alerts and camera access for video and visual detections. Keep the monitor open for camera use. Locking the phone or switching apps interrupts the camera. Enabling monitoring starts audio capture while the app is open so sound detection can continue with the screen locked. The viewer can receive background noise alerts when push is configured.

**Both cameras** appears when the monitor reports a supported front and rear camera pair. iPhone monitors save video-only recordings under **Files → On My iPhone → CribCall → CribCall**. The detailed status panel can show the Wi-Fi name and access point when the monitor grants precise location access. Stereo capture, the torch and motion readings depend on the hardware and active audio route.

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

Experimental sound direction estimation is off by default. To test it, add `--dart-define=CRIBCALL_SOUND_DIRECTION=true` when building the monitor and viewer. Stereo audio and both channel waveforms are available in the default build.

### Build for iPhone

On a Mac with Xcode, its iOS SDK and CocoaPods, run these commands from the project root.

```sh
flutter pub get
(cd ios && pod install)
open ios/Runner.xcworkspace
```

Choose the Runner target, set your signing team, select a connected iPhone and run. Allow Local Network, then test each role with an Android phone on the same Wi-Fi. The Runner scheme includes native tests for stereo playback and the bundled recognition models. [Flutter iOS setup](https://docs.flutter.dev/platform-integration/ios/setup)

### Optional Firebase push notifications
Local pairing and listening work without Firebase. To enable push notifications, configure your Firebase project:
```bash
cp android/app/google-services.json.example android/app/google-services.json
# Edit with your Firebase project credentials
```

For iOS, register the app bundle ID in Firebase, add your GoogleService-Info.plist to the Runner target resources in Xcode, enable the Push Notifications capability, and upload your APNs authentication key to Firebase. Deploy the updated noise notification function to your Firebase project. Grant notification permission on the viewer.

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

# Signal Direct — Mobile Camera Viewer (iOS & Android)

High-performance native-decoded **Blue Iris** mobile viewer built with **Flutter (Impeller GPU)** + zero-copy **Apple `VideoToolbox` (iOS)** and **Android `MediaCodec` (Android)** hardware video plugins.

Communicates **100% directly with your Blue Iris server** (no cloud relay, no desktop dashboard dependency).

---

## Phase 1 Highlights (Login & Live View)
- **Sign In Once, Never See Login Again:** Credentials are stored in iOS Keychain / Android Keystore with optional FaceID / Fingerprint unlock. Launches straight into your live camera wall.
- **Multi-Site Support with Auto Server Naming:** Add multiple Blue Iris servers with optional **Local LAN + External WAN** addresses (auto-probes fast LAN IP on Wi-Fi, falls back to port-forwarded WAN on 5G). Site names automatically populate from Blue Iris's `system name`.
- **Zero-Copy Hardware Video Decoding:**
  - **iOS:** Blue Iris `/video/{cam}/2.0` raw H.264/HEVC NALs → `VTDecompressionSession` → `IOSurface` `CVPixelBuffer` → Metal `FlutterTexture` (0 CPU frame copies).
  - **Android:** Blue Iris `/video/{cam}/2.0` raw H.264/HEVC NALs → Hardware `MediaCodec` (`KEY_LOW_LATENCY`) → GPU `SurfaceProducer` texture (0 JNI copies, respecting `maxSupportedInstances`).
- **Grid View (Default) & List View + Auto-Rotate + Never Crops Video:**
  - Portrait Grid automatically gives wide `32:9` panoramic cameras full row width and uses `BoxFit.contain` everywhere so video is never cropped.
  - Rotating to Landscape switches seamlessly into an edge-to-edge zero-waste mosaic wall.
  - Viewport-lazy decoding pauses off-screen scrolled cameras automatically to save battery and hardware decoders.
- **Instant Solo Full Screen + Hardware PTZ:**
  - Tap any camera for full-screen native HD/4K video, pinch-to-zoom (`1×–8×`), horizontal swipe Next/Prev camera, and auto-shown **8-way Hardware PTZ + Optical Zoom + Presets** when `ptz: true`.

---

## Building & Testing

### Option 1: Automatic Cloud Builds on GitHub Pro (Zero Local Installs)
1. Push this folder to a new GitHub repository.
2. Open the **Actions** tab → **Build Android & iOS**.
3. Download **`signal-direct-android-apk`** directly onto any Android phone to install & test immediately, and verify the macOS Xcode iOS build.

### Option 2: Run Live on iPhone / Android from Your Mac
```bash
flutter create --platforms=ios,android --org=com.signaldirect --project-name=signal_direct_mobile .
flutter pub get
flutter run --release
```
*(Note: `flutter create` only adds missing platform wrapper files like `Runner.xcodeproj` and `gradlew` without overwriting our custom `BlueIrisStreamPlugin.swift` and `BlueIrisStreamPlugin.kt`.)*


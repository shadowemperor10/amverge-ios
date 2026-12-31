# AMVerge v2.5.0 — Complete iOS Source (Ready to Compile into AMVerge.ipa)

## Overview
Native iOS port of open-source **AMVerge v2.5.0** using:
- **UI:** Prebuilt AMVerge v2.5.0 React frontend (`Resources/web/`) with mobile fixes (single-tap episode open, single-tap Export Now, range-based clips with no stuck resume loop, Settings compute-device support).
- **WebView + Media Server:** `MainViewController.swift` (`WKWebView` + `WKScriptMessageHandler` + native iOS `PHPickerViewController` / `UIDocumentPickerViewController`) and `LocalMediaServer.swift` (embedded `127.0.0.1` HTTP/1.1 server with `206 Partial Content` Range streaming).
- **Video Engine:** `VideoEngine.swift` (`AVFoundation` frame-accurate clip cutting via `AVAssetExportSession`, multi-clip merging via `AVMutableComposition`, direct export to iPhone Photos via `PHPhotoLibrary`, hardware `AVAssetReader` frame decoding, real **TransNetV2 ONNX** scene detection with `isFinite` NaN guard + visual MAD/histogram fallback, and `AVAssetImageGenerator` JPEG thumbnails).
- **AI Model Downloader:** `AiAndScoutEngine.swift` (real on-demand HTTPS downloads for TransNetV2 FP16, Depth-Anything-V2 Small INT8, SigLIP 2 Vision+Text+Tokenizer, UVR MDX-Net `Kim_Vocal_2`, and Anime Face YOLOv8s into `Documents/AMVerge/ai_env/packs/`).
- **Bridge:** `AMVergeBridge.swift` mapping frontend `window.AMVergeNative.invoke` commands to native Swift.

## Build Instructions (macOS + Xcode 15/16)
Run these commands from the extracted project root:

```bash
brew install xcodegen
xcodegen generate
pod install --repo-update
xcodebuild \
  -workspace AMVerge.xcworkspace \
  -scheme AMVerge \
  -configuration Release \
  -sdk iphoneos \
  -arch arm64 \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  AD_HOC_CODE_SIGNING_ALLOWED=YES \
  build

mkdir -p Payload
cp -r build/Build/Products/Release-iphoneos/AMVerge.app Payload/
zip -r -9 AMVerge.ipa Payload
```

## Notes for the Building AI
- **Bundle ID:** `app.amverge.mobile` | **Deployment Target:** iOS 16.0+ | **Swift:** 5.9
- **Dependencies:** `onnxruntime-objc` via CocoaPods (`Podfile` included).
- A ready-to-use GitHub Actions `macos-latest` workflow is also included at `.github/workflows/build-ios.yml`.
- If `xcodebuild` flags any minor Swift/CocoaPods syntax or SDK version warning on newer Xcode releases, patch directly in `Sources/*.swift` and re-run `xcodebuild`.

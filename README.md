# ALAD PRO — Online + Offline Translation

## Build
Push the repository to GitHub and run Actions → Build ALAD PRO APK. Download `ALAD-PRO-APK` from Artifacts.

## Translation modes
- **Gemini Online:** sends captured audio to Gemini; internet and a valid Gemini API key are required. Iraqi dialect and Fusha are available.
- **Offline Local:** uses Sherpa-ONNX streaming Zipformer English ASR and Google ML Kit on-device English-to-Arabic translation. It requires a one-time internet connection inside app settings to download the Zipformer archive and ML Kit Arabic translation model. After both downloads finish, recognition and translation run locally without internet.
- Offline Local output is standard Arabic (الفصحى). Iraqi dialect remains available in Gemini Online only; the on-device translation model is Arabic, not a dedicated Iraqi dialect model.
- Offline speech model is downloaded into app-private storage and is not bundled in the APK, keeping the APK smaller.
- The ASR model is English streaming Zipformer 20M. Actual latency and accuracy depend on phone CPU, audio quality and speech clarity.

## Audio capture
- Android playback capture on Android 10+ with system consent, or microphone mode with Android permission.
- Some source apps prevent playback capture.
- Floating translation overlay and session counters are supported.

## Offline setup
1. Install the APK.
2. Connect to internet once.
3. Open Settings and select Offline Local.
4. Tap “تنزيل وتجهيز نماذج العمل بدون إنترنت” and wait until “النماذج المحلية جاهزة”.
5. Start a session. After setup, turn off internet and use Fusha offline.

## Limitations
- Gemini itself is cloud-based and cannot work offline.
- Offline Iraqi dialect generation is not included.
- This source has not been built on GitHub Actions in this environment; run the workflow to validate the Android build.

## Analyzer compatibility fix
The streaming recognizer is created with the synchronous `OnlineRecognizer(OnlineRecognizerConfig(...))` constructor exposed by sherpa_onnx 2.0.3. The unsupported `createAsync` call was removed.

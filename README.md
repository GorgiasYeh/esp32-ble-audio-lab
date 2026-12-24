# esp32-ble-audio-lab

[繁體中文](README.zh-TW.md)

A pocket voice recorder built on the Waveshare ESP32-S3-Touch-ePaper-1.54 board. The device records and compresses speech, streams it over Bluetooth Low Energy, and keeps a copy on its SD card so that dropped audio can be recovered. The iOS and Android apps turn recordings into transcripts, summaries and translations.

This is a personal learning project. It is a generic experiment and contains no company code, specifications, APIs or recordings.

| E-paper screens (rendered on a Mac from the firmware's drawing code) | iOS app with the virtual device | 22-step protocol self-test |
|---|---|---|
| <img src="docs/images/epaper-screens.png" width="360" alt="Nine e-paper screens: standby, recording, syncing, info, power off and playback"> | <img src="docs/images/ios-recording.png" width="220" alt="iOS app showing a virtual e-paper device while recording"> | <img src="docs/images/ios-self-test.png" width="220" alt="Diagnostics tab with passing protocol checks"> |

## How it works

```mermaid
flowchart LR
  MIC[Microphone<br>ES8311] --> OPUS[Opus encoder<br>16 kHz, 24 kbps]
  OPUS --> SD[(SD card)]
  OPUS -->|live frames| APP[iOS / Android app]
  SD -->|missing frames and full files| APP
  APP --> NOTES[Transcript, summary,<br>translation]
```

- **No lost audio.** Every 20 ms frame has a sequence number. The app requests missing frames, then checks the complete file with CRC32.
- **One protocol, three implementations.** C, Swift and Kotlin are checked byte for byte against the same [`vectors.txt`](firmware/components/bap_proto/test/vectors.txt).
- **Development without hardware.** A virtual device runs inside both apps. The firmware's C logic also runs on a Mac and passes the same self-test as the board.
- **Encrypted pairing.** LE Secure Connections with numeric comparison. iOS setup uses AccessorySetupKit.
- **On-device first.** Transcription, draft summaries and translation run on the phone where supported. Claude summaries are optional and use your own API key.

## Measured on the board

| Test | Result |
|---|---|
| 30-minute stream (Mac as receiver) | 90,031 of 90,031 frames, 0 gaps |
| iPhone in foreground, background and locked | 50,768 of 50,768 frames, 0 disconnects |
| Opus encoding time per 20 ms frame | 7.6 ms average, 9.3 ms maximum |

Not verified yet: streaming during a phone call, walking out of range and back with the real board, and battery life. The Android app has paired with the board, but long background recording has not been tested. [`docs/plan.md`](docs/plan.md) has the full log, including failures (in Chinese).

## Repository layout

| Path | Contents |
|---|---|
| `firmware/` | ESP-IDF firmware, portable C protocol and device logic, host tests |
| `shared/BLEAudioKit/` | Swift package: protocol, virtual device, resend, transcripts and summaries |
| `ios/` | SwiftUI app |
| `android/` | Kotlin and Jetpack Compose app |
| `mac-sim/` | A Mac acting as the BLE device |
| `case/` | Parametric 3D-printed MagSafe case |
| `docs/decisions/` | 21 architecture decision records (in Chinese) |

## Try it

**No board needed.** Open `ios/BLEAudioRx.xcodeproj` in Xcode and run it on an iOS 26 or later simulator. It starts with the virtual device: tap PWR to record and hold it to stop. Transcription needs a real iPhone.

Run the tests on a Mac:

```sh
firmware/host_sim/run-tests.sh              # C firmware logic (needs CMake and Ninja)
cd shared/BLEAudioKit && swift test         # Swift package
cd android && ./gradlew :core:test          # Kotlin core (needs JDK 17 and the Android SDK)
```

Build the firmware. This needs macOS and ESP-IDF v5.5.6:

```sh
./scripts/fetch-reference.sh                # vendor example; the e-paper waveforms come from here
cd firmware/ble_audio && idf.py build
```

## License

Original work is licensed under [Apache-2.0](LICENSE). Some parts have other terms, including Espressif code that may only be used with Espressif products. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

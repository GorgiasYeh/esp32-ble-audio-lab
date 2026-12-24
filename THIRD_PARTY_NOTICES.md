# Third-party notices

The Apache-2.0 license in `LICENSE` covers the original work in this repository.
The parts below come from other projects and keep their own terms.

| Part | Origin | Terms |
|---|---|---|
| `firmware/ble_audio/components/codec_board/` | Espressif Systems | Espressif Modified MIT, **for use with Espressif products only**. See the `LICENSE` file in that folder. |
| `firmware/ble_audio/main/epd.c`, `epd.h` | Command sequence based on the [Waveshare ESP32-S3-ePaper-1.54 example](https://github.com/waveshareteam/ESP32-S3-ePaper-1.54), rewritten in C | The Waveshare repository has no license file. The Apache-2.0 license here covers only the original contributions in these files. |
| `android/gradle/wrapper/`, `gradlew`, `gradlew.bat` | Gradle | Apache-2.0 |

Not included in this repository:

- **Waveshare waveform tables (LUT)**: `scripts/make-epd-lut.py` extracts them at build time from the vendor example that `scripts/fetch-reference.sh` downloads.
- **PingFang TC glyphs**: `scripts/make-epd-font.swift` renders them at build time from the macOS system font.
- **ESP-IDF, `esp_audio_codec`, ML Kit, AndroidX and the Anthropic Java SDK**: downloaded by their build tools under their own licenses.

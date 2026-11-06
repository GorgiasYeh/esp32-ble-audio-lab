# firmware

ESP-IDF 專案，版本見 `docs/decisions/0001-esp-idf-version.md`（v5.5.6）。

## 環境
```sh
. ~/esp/esp-idf/export.sh   # 每個新 shell 執行一次
```

## 專案
| 資料夾 | 內容 |
|---|---|
| `hello_world/` | 從 `$IDF_PATH/examples/get-started/hello_world` 複製，target `esp32s3`（E0） |

```sh
cd firmware/hello_world
idf.py set-target esp32s3   # 已設定過，sdkconfig 已記錄
idf.py build
idf.py -p /dev/cu.usbmodem* flash monitor   # 板子到貨後
```

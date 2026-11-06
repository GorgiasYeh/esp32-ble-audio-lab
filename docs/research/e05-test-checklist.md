# E0.5 測試清單：iPhone 背景 / 鎖屏 / 通話中 BLE 接收

目的：確認自訂 GATT Notify（不靠 AVAudioSession）在各種 App 狀態下是否持續收、seq 有沒有缺口。
結果填回 `docs/plan.md` 的 E0.5 結果表。

## 共同準備
- [ ] Mac：`cd mac-sim && ./run.sh`；另開終端機 `caffeinate -dims` 防止 Mac 睡眠。Mac 與 iPhone 距離 1 m 內，中間無遮蔽。
- [ ] iPhone：關閉低電量模式；設有密碼（鎖屏偵測需要）；記下機型與 iOS 版本。
- [ ] 打開 BLE Audio Rx → 「連線」→ 狀態變「已訂閱」、MTU 有值、收到封包開始增加、吞吐量約 3.5 KB/s。
- [ ] **每一項開始前**按「開新 log 檔」與「重設統計」，記下 log 檔名與開始時間。
- [ ] 每一項結束時截圖 App 畫面（回到前景後），記下 mac-sim 終端機最後一行的 `sent / pending / dropped`。

## 測試項目
| # | 情境 | 時間 | 操作 |
|---|---|---|---|
| T1 | 前景 | 10 分 | App 停在前景；App 內「前景時保持螢幕常亮」打開（預設開，不必改手機的自動鎖定設定） |
| T2 | 背景 | 10 分 | 回主畫面，開其他 App（例如 Safari 看網頁）；螢幕保持亮 |
| T3 | 鎖定螢幕 | 10 分 | 按側邊鍵鎖屏，放著不動 |
| T4 | 通話：接聽 | 5 分 | 用另一支手機打給這支 iPhone，接起來講 5 分鐘；App 先放背景 |
| T5 | 通話：撥出 | 5 分 | 由這支 iPhone 撥出，通話 5 分鐘；App 先放背景 |

選做：
| # | 情境 | 操作 |
|---|---|---|
| T6 | 通話中 App 在前景 | 通話時切回 App 看數字是否持續增加 |
| T7 | 系統終止後喚醒 | App 在背景時開大量其他 App 迫使系統回收，觀察 log 是否出現 `state_restored` |
| T8 | 離開範圍再回來 | 拿著 iPhone 走遠到斷線，2 分鐘後回來，看是否自動重連（`disconnected` → `connected`） |
| T9 | FaceTime / LINE 通話 | 同 T4/T5，但用網路通話 App |

## 每項要記錄的數據
| 欄位 | 從哪裡看 |
|---|---|
| 機型 / iOS 版本 | 設定 › 一般 › 關於本機 |
| 開始 / 結束時間 | 手錶，或 log 第一行與最後一行 `time` |
| 預期封包數 | 時長（秒）× 50（例：10 分 = 30000） |
| received（收到） | App 畫面或 log 最後一行 |
| lost（遺失） | 同上 |
| max_gap（最大單次缺口） | 同上；× 20ms = 最長中斷時間 |
| gap_events（缺口次數） | log 最後一行 |
| dup / out_of_order | log 最後一行 |
| 斷線次數 | App 畫面；log 內 `disconnected` 列數 |
| 平均 KB/s | log 最後一行 `kBps_avg`（應約 3.5） |
| MTU | App 畫面 / log `mtu` 欄 |
| log 時間跳空 | 檢查 `stat` 列相鄰 `time` 差是否 > 2 秒（跳空代表 App 沒被喚醒收包） |
| mac-sim sent / dropped | 終端機最後一行；`sent` 應 ≈ received + lost |
| log 檔名 | App 畫面 |
| 備註 | 通話音質是否受影響、是否有系統提示等 |

快速檢查 log（Mac 上，把 log 從 iPhone 拷出後）：
```sh
tail -1 rx-*.csv                                   # 最後統計
grep -c ',disconnected,' rx-*.csv                  # 斷線次數
grep ',gap,' rx-*.csv | head                       # 每次缺口
awk -F, '$3=="stat"{print $2}' rx-*.csv | awk 'NR>1 && $1-p>2{print "跳空 " p " → " $1 " 秒"} {p=$1}'
```

## 判定
- 通過：lost = 0、斷線 0 次、無 > 2 秒跳空。
- 有條件通過：有缺口但自動恢復；記錄最大缺口長度，評估 E5 補傳要多大的 SD 緩衝。
- 不通過：停止接收直到回到前景，或通話期間完全收不到。

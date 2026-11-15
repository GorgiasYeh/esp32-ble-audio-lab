# iPhone 14 Pro 與 MagSafe 機構數據

用途：設計磁吸在 iPhone 背後的外殼。數字都來自 Apple 官方文件，單位 mm。
座標：**看手機背面**，原點在左上角（相機那一角），往右為 X、往下為 Y。

## iPhone 14 Pro（官方 Dimensional Drawings，2022-09-21 版）

| 項目 | 數值 |
|---|---|
| 機身 寬 × 長 × 厚 | 71.45 × 147.46 × 7.85 |
| 相機凸台範圍 | X 0 → 44.12、Y 0 → **45.61**（下緣） |
| 相機凸台高度 | 背玻璃 → 凸台 1.85；→ 鏡頭玻璃 4.18 |
| MagSafe 中心 | X 35.73（機身中線）、Y **75.40** |
| MagSafe 區域直徑 | 57.50（不可放金屬／磁性材料，MagSafe 磁鐵除外） |
| 天線區（不可擋金屬） | 頂部 Y 0 → 26.98 右側一塊；底部 Y 117.48 → 126.57 |

**MagSafe 中心到相機下緣 = 75.40 − 45.61 = 29.79 mm**，這就是 Apple 規定「30 mm」的由來。

## MagSafe 配件規範（Accessory Design Guidelines，2026-10-30 版，第 41 章）

| 項目 | 數值 |
|---|---|
| 磁鐵環 外徑 / 內徑 | 54.10 / 46.00 |
| 吸附面範圍 | 從環中心往手機頂端 **≤ 30 mm**；可任意角度吸附的話，半徑 ≤ 30 mm |
| 超出 30 mm 的部分 | 要離手機背面至少 6 mm |
| 吸力 | 650–1510 gf |
| 對位誤差 | ≤ 1.55 mm（自動對位） |
| 手機殼背面厚度 | ≤ 2.1 mm（所以配件隔著 MagSafe 殼也吸得住） |
| 磁鐵材質 | N48H 釹鐵硼；背面加低碳鋼 DC shield 導磁 |

## 對本專案的意義
- 外殼吸附面若 ≤ 60 × 60 mm 且以 MagSafe 中心置中，就不會碰到相機。
- 裸機、MagSafe 手機殼都能用；**非 MagSafe 的殼**要在殼上貼一個 MagSafe 磁吸環貼片。

## 來源
- https://developer.apple.com/accessories/dimensional-drawings/ （iPhone 14 Pro PDF）
- https://developer.apple.com/accessories/Accessory-Design-Guidelines.pdf （第 41 章 MagSafe Attach）

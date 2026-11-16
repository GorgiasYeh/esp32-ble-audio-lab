# MagSafe 外殼（第一版，配置 A）

決策與理由：`docs/decisions/0015-magsafe-case-layout.md`。

## 產生模型
```bash
python3 -m venv case/.venv
case/.venv/bin/pip install manifold3d numpy matplotlib
case/.venv/bin/python case/magsafe_case.py   # 產生 out/*.stl，並做干涉檢查
case/.venv/bin/python case/preview.py        # 產生 out/preview.png
case/.venv/bin/python case/assembly_steps.py # 產生組裝步驟圖、爆炸圖
case/.venv/bin/python case/section.py        # 產生剖面圖
case/slice.sh                                # 切片（MK3S+、PETG）
case/.venv/bin/python case/printability.py   # 可列印性檢查（懸空、薄壁、窄縫）
```
所有尺寸在 `magsafe_case.py` 開頭；標「估」的是從照片推算，試印後校正。

## 列印
手邊的印表機：**Original Prusa i3 MK3S+**（2026-11-16 確認）。成型尺寸 250 × 210 × 210 mm、噴嘴 0.4、線材 1.75 mm、從 SD 卡列印。
- 切片：PrusaSlicer，印表機選「Original Prusa i3 MK3S & MK3S+」，線材選該廠牌的 PETG（沒有就「Generic PETG」），存成 .gcode 放 SD 卡。
- 命令列切片：`case/slice.sh` → `out/magsafe_case_MK3S_PETG.gcode`（兩件同一盤，0.20mm QUALITY、Generic PETG）。估約 1 小時 40 分、16 g。
  - PrusaSlicer 會警告「Floating bridge anchors, Long bridging extrusions」：是 PWR 舌片底面（懸空約 10 mm）和側壁開孔頂部的橋接。**不要開支撐**，支撐會卡在縫和孔裡拆不掉；舌片上下縫已放寬（`PWR_SLOT_TOP`、`PWR_SLOT_BOTTOM`），印完用美工刀劃過三條縫，確認舌片能自由動。
- PETG 在光滑 PEI 鋼板上黏太緊，拔的時候可能扯壞板面：先塗一層口紅膠當隔離層（粉面 PEI 板不用）。

- `out/front_shell.stl`：前殼，螢幕窗那面朝下。
- `out/back_cover.stl`：背蓋，貼手機那面朝下（磁吸環凹槽在這面）。
- PLA 或 PETG，層高 0.2，噴嘴 0.4，不需支撐（側壁開孔頂部是小跨距橋接）。
- STL 是通用格式：任何 FDM 印表機都能用，先在切片軟體（Bambu Studio、OrcaSlicer、PrusaSlicer、Cura）轉成該機器的 G-code。
- 配合間隙 `FIT = 0.25`（印表機精度不確定，先放寬）；太鬆會晃就改 0.15–0.2，太緊塞不進就改 0.3。光固化（樹脂）機也能印，但尺寸會略大、比較脆，間隙要另外調。

## 可列印性檢查（`printability.py`）
逐層切片找：比 1 條線（0.45）薄會消失的地方、比 2 條線（0.9）薄的地方、比 0.5 窄會黏起來的縫、朝下的懸空面，並讀 G-code 裡切片軟體實際產生的懸空外牆與橋接。

2026-11-16 結果（已修正後）：
- **已修**：
  - 外殼轉角壁厚只有 0.05 mm → `OUT_R` 6 改 3，變 1.29 mm。
  - BAT 插頭凹槽打穿磁吸環凹槽 → 超出環內圈的部分改淺。
  - 背蓋定位邊在螺柱旁的細片 → 整塊切掉。
  - PWR 自由端縫 0.5 → 0.6；舌片外側淺挖延伸進縫裡（消掉縫邊細片）。
  - 喇叭定位框壁 0.8 → 1.0；SD 指甲槽深 0.6 → 0.5（側壁留 1.0）。
  - 0.4 mm 楔形窄縫：左上定位肋延伸到側壁、跟螺柱連成一塊；背蓋下方兩根壓板柱在定位邊高度內跟定位邊連起來。
- **沒辦法再改、可以接受**：
  - PWR 舌片 0.8 mm：設計上就是兩條線，要薄才好按。
  - 側壁開孔頂（USB-C 約 9 mm、SD 約 12 mm）的橋接：要不用橋接得把孔頂做成 45° 尖頂，USB-C 要高 4.5 mm，側壁放不下。PETG 橋接 10 mm 左右沒問題。
  - PWR 上縫頂、舌片底面懸空約 10 mm：舌片要沿 Y 才耐用，就一定是水平的縫；已把縫放寬。
  - 背蓋磁吸環凹槽頂是 4 mm 寬的環形橋接：背蓋另一面有柱子和定位邊，不能翻過來印。表面會比較粗，貼紙還是貼得住。
  - BAT 凹槽與磁吸環凹槽之間的隔牆 0.5 mm、一層高：再寬就撞到 BAT 插頭。

## 板子怎麼固定
板子不鎖螺絲，是被夾住的（見 `out/section.png`）：
- 正面：螢幕泡棉撐住中間，前殼兩根短柱撐住下緣兩個鎖孔。
- 背面：背蓋四根柱子壓住四個鎖孔的銅墊。
- 左右上下：側壁和定位肋限制位置。

## 按鍵
都在左側壁：
- **PWR：橫向彈性舌片。** 側壁切 U 字形縫，留一片長約 10 mm、高 5 mm、厚 0.8 mm（兩圈外牆）的舌片。轉軸在上方（BOOT 孔下面），自由端在 PWR 按鍵上。外側挖淺 0.7 mm，摸得到位置，也比較不會在口袋裡誤按。
  - 舌片沿 Y 方向，彎的時候順著外牆的線，不是拉層間黏合（FDM 最弱的方向）。
  - 估算（E≈3 GPa）：根部應力約 18 MPa、按壓力約 2.6 N。第一版是沿 Z 方向、厚 1.0 的短舌片，估約 54 MPa、9 N，太硬也容易裂，已改掉。
  - 按了沒反應：把 `PWR_NUB` 從 0 改成 0.3 或 0.5（舌片內側加凸點）。
  - 一直被按住（開不了機或一直重開）：`PWR_NUB` 改回 0；干涉檢查也會報「PWR 按鍵」。
  - 建議用 PETG 印；PLA 比較脆，也怕熱。
- **BOOT：Ø2 mm 針孔。** 只有燒錄時才要按，用 SIM 卡針按；也避免放口袋時誤按。

## 組裝
1. MagSafe 磁吸環貼片貼進背蓋外側的環形凹槽（厚度先假設 0.8 mm，買到後量了改 `RING_T`）。
2. 喇叭振膜朝下放進前殼的喇叭框。
3. 板子螢幕朝下放進前殼，USB-C 對準下側開孔。
4. 綠色墊片、電池放回板子背面，插好電池與喇叭插頭。
5. 蓋上背蓋，用原廠 M2 自攻螺絲鎖 3 顆。

## 試印要確認
- 螢幕窗是否對準可視區（`SCREEN_C`、`WINDOW`）。
- USB-C、SD 卡、BOOT/PWR、麥克風孔位置。
- 背蓋柱子是否剛好壓住板子、螢幕不會晃。
- 排母頂端是否比背面低（不能碰到手機）。

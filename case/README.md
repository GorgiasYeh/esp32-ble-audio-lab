# MagSafe 外殼（第一版，配置 A）

決策與理由：`docs/decisions/0012-magsafe-case-layout.md`。

## 產生模型
```bash
python3 -m venv case/.venv
case/.venv/bin/pip install manifold3d numpy matplotlib
case/.venv/bin/python case/magsafe_case.py   # 產生 out/*.stl，並做干涉檢查
case/.venv/bin/python case/preview.py        # 產生 out/preview.png
case/.venv/bin/python case/assembly_steps.py # 產生組裝步驟圖、爆炸圖
case/.venv/bin/python case/section.py        # 產生剖面圖
```
所有尺寸在 `magsafe_case.py` 開頭；標「估」的是從照片推算，試印後校正。

## 列印
- `out/front_shell.stl`：前殼，螢幕窗那面朝下。
- `out/back_cover.stl`：背蓋，貼手機那面朝下（磁吸環凹槽在這面）。
- PLA 或 PETG，層高 0.2，噴嘴 0.4，不需支撐（側壁開孔頂部是小跨距橋接）。
- STL 是通用格式：任何 FDM 印表機都能用，先在切片軟體（Bambu Studio、OrcaSlicer、PrusaSlicer、Cura）轉成該機器的 G-code。
- 配合間隙 `FIT = 0.25`（印表機精度不確定，先放寬）；太鬆會晃就改 0.15–0.2，太緊塞不進就改 0.3。光固化（樹脂）機也能印，但尺寸會略大、比較脆，間隙要另外調。

## 板子怎麼固定
板子不鎖螺絲，是被夾住的（見 `out/section.png`）：
- 正面：螢幕泡棉撐住中間，前殼兩根短柱撐住下緣兩個鎖孔。
- 背面：背蓋四根柱子壓住四個鎖孔的銅墊。
- 左右上下：側壁和定位肋限制位置。

## 按鍵
都在左側壁：
- **PWR：彈性舌片。** 側壁切 U 字形縫，留一片 4.5 × 9 mm、厚 1.0 mm 的舌片，轉軸在螢幕那側。手指壓舌片自由端附近，舌片往內彎去按板子上的按鍵。外側挖淺 0.5 mm，摸得到位置。
  - 按了沒反應：把 `PWR_NUB` 從 0 改成 0.3 或 0.5（舌片內側加凸點）。
  - 一直被按住（開不了機或一直重開）：`PWR_NUB` 改回 0；干涉檢查也會報「PWR 按鍵」。
  - FDM 印的時候舌片是垂直的層，彎的方向和層線平行，不容易斷。PLA 比較脆，PETG 比較耐按。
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

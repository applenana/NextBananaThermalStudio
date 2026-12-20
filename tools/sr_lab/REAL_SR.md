# 真实红外训练与 3× 对照实验

本文记录第二轮。当前命令行默认设置及后续复测见 [Deep、Focus 与 Motion](DEEP_SR.md)。

**优先看实拍 00000004 上的引脚和亮点。** 右上为上一版回投 CNN，下中为新版细节增强，下左为自适应，下右为纹理微调。细节增强更容易看清边界，自动模式的灰度偏差更小。额外放大局部对比会改变亮点形状，不能按显示图读温度。

这轮只更改独立实验和命令行工具。应用保留 PFT、现有滤波与测温管线。无实拍高分辨率配对，无视频、硬件帧率或 Flutter 页面验收。

## 选择模式

| `upscale.py` 参数 | 用途与取舍 |
| --- | --- |
| `--mode auto`（第二轮默认） | 自动估计模糊和噪声，优先保留结构，重噪声下可能抹掉弱线条 |
| `--mode crisp` | 更适合观察板上引脚。提高去模糊量，增加有上限的局部对比度。纹理复杂处可能出现块状边界 |
| `--mode texture` | 第四阶段微调，偏重局部纹理。可能保留更多颗粒 |
| `--mode clean` | 假设无附加噪声或模糊，适合已处理的清晰图 |
| `--mode previous`、`--denoise` | 分别复现上一版的细节加回投和强降噪模型 |

## 数据与训练

训练只读公开红外图，用户温度帧仅在本地评测。下载脚本固定源版本，按文件摘要核对训练图和 M3FD 验证图。权重为本地实验产物。训练数据的上游授权范围尚未逐项确认，发布或商用前需另行核查。

1. 在 [RobotFlowLabs 数据集的 VIVID++ 实拍子目录](https://huggingface.co/datasets/robotflowlabs/anima-thermal-synthetic/tree/4436fe909bdd5971810f900dfe142e54e3bb87c3/train/vivid/thermal_real) 取 399 张 320×256 的 16 位图，每张取 48 块，加 6,144 块合成图形，共 25,296 块，训练 9,600 步。未用同库的合成热像。
2. 从 [M3FD 红外训练集](https://huggingface.co/datasets/WhaleSea00/M3FD_Yolo/tree/0ab911c13561c4b87c9fa06661736a42c7622f32/M3FD_IR_YOLO/train/images) 文件列表第一页每 20 张取 1 张，共 50 张，每张再抽 384 块。用 44,496 块训练退化估计网络 6,000 步，再继续训练主网络 9,600 步。
3. 重新采样 44,496 个图块，加入旋转、行列噪声、平滑背景和较强模糊，继续训练 9,600 步。保留此版作为自动模式。主网络有 6 个残差块，在两种尺度的高通分量上预测 3× 子像素残差，叠加到双三次基线。推理时平均四个翻转方向的预测。
4. 另存纹理微调版。加入低对比细线、随机纹理和局部标准差损失，再训练 7,200 步。它是在看过 M3FD 验证失败样本后制作的探索版本，未替换冻结的自动模式。

## 结果与局限

表格每格为平均 PSNR（dB）和 SSIM。统一输入为 120×90，输出 360×270，裁去 3 个输出像素边缘。SSIM 用 11×11 高斯窗。在真实红外参考图上模拟退化，尚未标定 StarThermal 的真实光学点扩散函数。

| 条件 | 上一版回投 | PFT L1 | PFT TV | 新自动 | 纹理微调 |
| --- | --- | --- | --- | --- | --- |
| M3FD 留出 32 张，3×3 平均 | 42.42 / .974 | 41.72 / .974 | 40.81 / .968 | **43.20 / .978** | 43.01 / .978 |
| 同 32 张，随机退化 | 35.57 / .898 | 33.31 / .799 | 32.13 / .736 | **37.80 / .939** | 37.99 / .943 |
| LLVIP 50 张，3×3 平均 | 48.31 / .992 | 46.92 / .991 | 46.28 / .990 | 48.66 / .993 | 48.45 / .993 |
| 同 50 张，σ=1.3 模糊加 0.008 噪声 | 40.10 / .960 | 38.01 / .926 | 36.88 / .894 | 43.38 / .980 | 43.16 / .979 |
| 同 50 张，方向模糊、0.018 噪声及列偏差 | 35.53 / .889 | 32.07 / .737 | 30.57 / .648 | 40.06 / .960 | 40.09 / .961 |
| 上轮 12 张，3×3 平均 | 36.39 / .907 | 36.18 / .912 | 35.70 / .901 | 36.70 / .911 | 36.59 / .913 |
| 上轮 12 张，模糊加噪 | 33.73 / .864 | 33.36 / .849 | 33.04 / .828 | 35.02 / .872 | 35.08 / .876 |

- [LLVIP 样例](https://github.com/Pipipitwo/LEDFusion-main/tree/9e3fe4d9d10566b931058cb9cd2abe3ba3a0cb4f/test/LLVIP/ir)的低噪声图在首次测试中被错误去模糊，均值只有 43.37 dB。为此根据局部对角差分能量添加低噪声保护。表中 LLVIP 是复测，不能算独立盲测。
- 自动模式冻结后才评估 [M3FD 验证集](https://huggingface.co/datasets/WhaleSea00/M3FD_Yolo/tree/0ab911c13561c4b87c9fa06661736a42c7622f32/M3FD_IR_YOLO/val/images) 32 张。与此次训练文件无字节级重复，同数据集可能有相近场景。随机退化用 σ=0.8–1.65 高斯模糊、3×3 平均、0.006–0.022 灰度噪声和 0.002 行偏差。自动模式 PSNR 在 31/32 张超过上轮，梯度误差均值从 2.258 降到 1.800。细线和树枝仍会丢失，尤其见 stress_02221 的电线和 stress_01474 的树冠。增强模式在此组为 35.82 dB，不能用自动模式的成绩代表它。
- 10 帧实拍没有 360×270 真值。缩至 40×30 再重建 120×90，自动模式平均 33.59 dB，上一版 33.65 dB。虽然 9 帧略有提升，但 00000007 下降 1.86 dB。合成靶标自动模式 25.49 dB，仍低于 PFT TV 的 27.27 dB。
- 独立断线靶标有 8 条斜线和中央空隙。用同一随机种子生成 24 份独立噪声，σ=1.2 模糊、噪声标准差 0.018 时，上一版、自动、细节增强、纹理微调的线心对比度相对参考分别为 64.9%、51.9%、69.6%、57.5%。中央空隙的平均绝对偏差分别为 2.43、0.34、0.38、0.35 灰阶。低噪声 0.008 时增强模式线心对比度达 95.0%，但空隙偏差 1.84，高于自动模式的 0.91。对比度不是分辨率或检出率。

Windows RTX 5080、PyTorch 2.11.0+cu128、单帧 FP32 推理。跳过前 5 次 120×90 输入后记时，含 CPU 与显卡传输。自适应、细节增强、纹理微调的中位耗时依次为 13.02、13.92、12.89 ms，P95 为 14.39、15.00、15.25 ms。同期运行的 PFT L1 和 TV 约 73 ms，上一版回投 CNN 约 0.62 ms。主机负载未锁定，未计读盘、界面及采集耗时。不能由此推导应用帧率。

## 本机复现

项目根目录运行。独立 CSV 工具需要 NumPy、OpenCV 和 PyTorch，支持 CPU 和 CUDA。提供 120×90 的 x,y,temperature_c 三列原始 CSV，输出为 8 位灰度 PNG，不改写原文件。全套对照还需要 CUDA、einops、PFT 引擎和[上一轮准备的 PFT 权重](README.md#复现)。

```powershell
$env:PYTHONPATH="$PWD/build/thermal-cuda-site;$PWD/tools/photo_ai"
python tools/sr_lab/upscale.py "<原始帧.temperature.csv>" result.png --mode crisp
python -m unittest discover -s tools/sr_lab

# 准备参考图和验证集
python tools/sr_lab/get_ir.py
python tools/sr_lab/llvip.py
python tools/sr_lab/vivid.py --m3fd
python tools/sr_lab/vivid.py --validation
python tools/sr_lab/compare_real.py "<原始温度 CSV 目录>"
python tools/sr_lab/report.py --real
python tools/sr_lab/lines.py
```

在 `build/sr2/compare.html` 打开对照，保留同级图片子目录。各组 CSV 和灰度图仅保存在本机 build 下。清理构建前请备份需要的结果。

重新训练需要另取 VIVID++，保留上面下载的 M3FD train 子集。训练只向 build/sr2 写入权重，各阶段会覆盖同名实验文件。需更换推理权重时先比对结果，脚本默认使用 tools/sr_lab/weights 中本次验证过的文件。

```powershell
python tools/sr_lab/vivid.py
python tools/sr_lab/train_real.py
python tools/sr_lab/train_real.py --extended
python tools/sr_lab/train_real.py --sensor
python tools/sr_lab/train_texture.py
```

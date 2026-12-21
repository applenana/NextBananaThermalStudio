# 单帧热成像 3× 超分实测

## 六轮训练拼图

在仓库根目录使用已安装 NumPy、OpenCV 和 PyTorch 的 Python。先按[第六轮复现说明](CALIBRATED_SR.md#原理与复现)准备 `build/sr6/holdout` 和 `manifest.json`，并运行 `compare6.py` 保存浮点输入和参考图。

```powershell
python tools/sr_lab/atlas.py
# 如有旧版 PFT TV 权重、对应清单及 einops，可将基线从双三次插值换成旧模型
python tools/sr_lab/atlas.py --pft build/thermal-models/weights
```

打开 `build/sr-atlas/index.html`，可在训练轮次、同图对照、局部放大和滑动比较之间切换，保存当前视图为 PNG。按训练轮次查看时，可固定一个场景。完整分数见同目录 `metrics.csv`。

六景均为 M3FD 红外验证集中心 360×270 区域。前四景使用模拟光学模糊、面积降采样与噪声，后两景另加行列条纹。拼图逐行标明样本编号。所有模型使用同一行的 120×90 原始浮点输入，PFT TV 也不加应用双边滤波。计分沿用 `report.py` 的 3 像素裁边和 SSIM 窗口。展示用统一灰度，低分辨率格按最近邻显示。各轮列出的代表模型按功能选择，未按单图最高分筛选。六个示例不能用于推断总体排名。

## 模式选择

建议先用[第五轮 Inspect](SPATIAL_SR.md) 看实拍细节与近距离热点。明显行列条纹或重视目标灰度时可用[第六轮 Calibrated](CALIBRATED_SR.md)。普通场景保真保留 Resolve。

独立命令行工具默认使用 [Resolve 保真融合模型](REFINED_SR.md)。看电路板引脚可选 `--mode board`，高噪声下的细弱断线可对照 `--mode fine`。需要更快的推理或处理拖影时，仍可选[第三轮 Deep、Focus、Motion](DEEP_SR.md)。[第二轮模型](REAL_SR.md)可用 `--mode auto` 和 `--mode crisp`，下文保留首轮对照。

首轮推荐 **细节 CNN 加回投**（`projected`）。它在实拍小亮点和暗部噪声间的取舍较好，也适合低延迟显示。已有模型中优先试 PFT L1，尤其是输入干净、在意结构相似度的照片。高噪声时可试降噪 CNN（`local`），代价是低对比纹理容易被抹平。这里保留首轮实验记录。当前 Windows 应用使用[自训模型和 v2 运行包](../photo_ai/MODELS.md)。

## 为什么看起来更糊

旧版 PFT [显示链路](../../lib/render/ai_super_resolution.dart)在原分辨率上调用[渲染管线](../../lib/render/render_pipeline.dart)，先在摄氏度空间执行双边滤波，再送归一化灰度给模型。默认空间和温度标准差都为 1.5，实时 AI 快捷预设为 0.79 和 0.50。实验固定每帧原始温度范围，只改变滤波和模型，便于隔离影响。应用自动色阶会按插值结果取范围，实际画面可能略有差异。

10 帧实拍的 PFT TV 输出缩回原尺寸后，相对原图的平均绝对误差从不滤波的 1.34 灰阶，增加到快捷预设的 2.29 和默认滤波的 3.93（满量程 255）。双三次对应 1.20、2.71、3.92。这个指标包含降噪带来的偏差，不单独代表质量。查看 `00000002` 右上方一组亮点，默认滤波已明显削弱对比度。查看 `0000000A` 手指间的暗区，直接输入 PFT TV 又会放大噪声、产生斜网纹。

## 同尺寸对照

下表每格为平均 PSNR（dB）与 SSIM，越高越好。比较对象都是未做应用双边滤波的输入。每图先算再平均，统一裁去 3 个输出像素的边缘，SSIM 使用 11×11 高斯窗，σ 为 1.5，只取有效区域。

| 方法 | 公开红外图，面积采样 | 同图，模糊加噪 | 实拍降采样回测 |
| --- | --- | --- | --- |
| 双三次 Catmull-Rom | 34.91 / .901 | 32.45 / .854 | 32.99 / .796 |
| Lanczos 4 | 35.45 / .904 | 32.78 / .856 | 33.15 / .797 |
| PFT TV | 35.70 / .901 | 33.04 / .828 | 33.34 / .804 |
| PFT L1 | 36.18 / **.912** | 33.36 / .849 | 33.61 / **.808** |
| DRCT-L 8× | 35.59 / .902 | 32.82 / .860 | 33.35 / .798 |
| SwinFuSR 8× | 34.26 / .893 | 32.28 / .855 | 32.91 / .793 |
| ChaSNet 2× | 28.21 / .820 | 28.39 / .804 | 28.51 / .762 |
| 降噪 CNN | 35.50 / .882 | **34.09** / .861 | 33.13 / .780 |
| 细节 CNN | 36.18 / .899 | 33.82 / .864 | 33.57 / .795 |
| 两版 CNN 等权平均 | 36.01 / .894 | 34.06 / **.865** | 33.46 / .790 |
| 细节 CNN 加回投 | **36.39** / .907 | 33.73 / .864 | **33.65** / .802 |

- 去重后 10 帧 StarThermal CSV 的温度矩阵各不相同，部分场景相近。原生 120×90 → 360×270 没有高分辨率真值，只看观感和回投偏差。回测为 40×30 → 120×90，原帧自身也有噪声。
- [SeAFusion 的 12 张红外样例](https://github.com/Linfeng-Tang/SeAFusion/tree/f217e1cd4b1cda8ca505d70cfb98481fac552408/test_imgs/ir)各中心裁出 360×270，按 3×3 平均得到 120×90。另一组先做 σ=1.3 的高斯模糊，平均后加标准差 0.008 的归一化高斯噪声。退化是假设，未标定镜头。这些图未参与训练，但用于方案选择，不能当作独立盲测。
- 公开面积采样组，回投版对 PFT L1 的 PSNR 在 9/12 张占优，SSIM 仅 1/12 张占优。Sobel 梯度均方根误差依次为 2.42、2.50，PFT TV 为 2.61。实拍回测回投版对 L1 的 PSNR 仅 5/10 帧占优，均值差约 0.04 dB。
- 单张合成靶标有 2–6 像素宽的线对、间距 3–8 像素的双热点及低对比斜线。PFT TV 在此图领先（27.27 dB，回投版 24.69 dB），但最细一组线和最近的热点仍无法可靠分开。不能将推断亮点当作新测温点。

## 模型和耗时

两版 CNN 均从零训练，只用了 4,096 块程序生成的渐变、矩形与椭圆图案，每版 5,600 步。网络包含 8 层无偏置卷积，在低分辨率高通分量上预测 3× 子像素残差，叠加到双三次基线。细节版训练时噪声标准差最高 0.003，降噪版最高 0.012，并加入更强的模糊。回投版将结果做面积缩小，用输入减去缩小图，将残差双三次放大后加回 65%。这个系数是探索性选取，可能补回传感器噪声。

RTX 5080、Windows、Python 3.13、torch 2.11.0+cu128，单帧 FP32。末轮 120×90 热推理中位耗时为回投版 1.54 ms、降噪版 1.27 ms、PFT 两版约 189 ms。较早一轮 PFT 约 82–83 ms，主机负载未控制。其他批次 ChaSNet 约 63 ms、DRCT-L 363 ms、SwinFuSR 4,883 ms。计时含张量传输与读回，跳过最初两次同尺寸计时，不含文件读写、非原生倍率对齐、Flutter 显示或传感器延迟。未验证连续视频闪烁、端到端帧率和移动端表现。

- [Thermal-PFT](https://github.com/guillepinto/THERMAL-PFT-SR) 两版使用[当前引擎与固定权重](../photo_ai/MODELS.md)。[PBVS DRCT-L](https://github.com/Raojiyong/PBVS_TSR) 和 [SwinFuSR](https://github.com/VisionICLab/SwinFuSR) 用历史适配器，后者为 robust03 零可见光引导，8× 输出按面积降到 3×。
- [ChaSNet](https://github.com/kalpeshjp89/ChasNet/tree/82da6f4955886c5ef9dfc58ab6a3ec9ba48fab91/x2) 用作者两个生成器的均值，复制三通道、反射补到 4 的倍数、输出通道取平均、2× 双三次补到 3×。两网络均设 eval 时有两张面积采样图出现非有限值。表中复现作者 OUR_model.test 仅第一网络切 eval 的做法。成绩限定于此适配方式。
- [NTIRE 2026 红外遥感](https://github.com/Kai-Liu001/NTIRE2026_infraredSR) 和 [热像 IMDN](https://github.com/Kronbii/thermal-super-resolution) 仅调研，未纳入排名。前者的遥感任务与近场热像有差异，后者本轮未取得可验证的 3× 权重。

## 复现

从项目根目录运行。单图工具只需要带 NumPy、OpenCV、PyTorch 的 Python，支持 CPU 和 CUDA。首轮两份自训权重随脚本提供。输入为带表头的 x,y,temperature_c 三列 CSV，输出单通道 8 位 PNG。可加 `--denoise`。图片和指标写在忽略目录，为保留结果请在清理 build 前备份。

```powershell
# 本机现有 CUDA 环境，其他环境可使用自己的 torch 和 einops
$env:PYTHONPATH="$PWD/build/thermal-cuda-site;$PWD/tools/photo_ai"
python tools/sr_lab/upscale.py "<原始帧.temperature.csv>" result.png --mode previous
python -m unittest discover -s tools/sr_lab
```

完整对照需要 CUDA 和 `build/thermal-models/weights` 下的 [PFT 权重及 manifest.json](pft-manifest.json)。新数据集请使用干净的 build/srlab 目录，避免混入旧结果。

```powershell
python tools/sr_lab/get_ir.py
python tools/sr_lab/bench.py "<原始温度 CSV 目录>"
python tools/sr_lab/report.py
```

- 在 `build/srlab/compare.html` 拖动滑块，保留同级子目录。各组 CSV 记录逐图结果。原始温度 CSV 和外部图像、第三方权重均不提交。
- 要重训，分别运行 `python tools/sr_lab/train.py` 和带 `--detail` 的同一命令，评测时加 `--weights build/srlab`。CUDA 训练可能存在数值差异。
- 可选的 8× 对照需使用提交 `85377b8` 中的 `tools/photo_ai/weights-manifest.json` 作为缓存的 manifest.json，并准备其列出的四份权重。运行 `git archive --format=zip -o build/srlab/old.zip 85377b8 tools/photo_ai/vendor tools/photo_ai/engine.py` 和 `Expand-Archive build/srlab/old.zip build/srlab/old`，再为 bench.py 添加 `--legacy`。
- 可选的 ChaSNet 对照需将上述固定版本 x2 下的 `models/modules/block.py`、`196000_G.pth`、`68000_G.pth` 放在 build/srlab 根目录，运行 `python tools/sr_lab/chas.py`。脚本先检查文件摘要。完成可选对照后再次运行 report.py。

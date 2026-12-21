# 第六轮热成像单帧 3× 超分

**查看实拍引脚和近距离双点先选 Inspect，压制行列条纹、还原小目标强度可选 Calibrated。** 命令行默认保留 Resolve。三个选择均可在本机 `build/sr6/compare.html` 中直接对比。默认画面是实拍 00000004，左侧是带应用默认滤波的 PFT TV，右侧是直接从同一帧温度 CSV 重建的 Calibrated。两者的前处理也有区别。

## 新留出集

从[固定版本 M3FD](https://huggingface.co/datasets/WhaleSea00/M3FD_Yolo/tree/0ab911c13561c4b87c9fa06661736a42c7622f32/M3FD_IR_YOLO)额外抽取 144 张验证图。与此前数据合计 1,746 张，逐文件校验和解码灰度查重，未发现完全相同的图。同源近似场景仍有可能。沿用[第五轮的观测和评分方法](SPATIAL_SR.md#测试设计)，四组共享同一批背景。真实红外画面作参考，模拟 120×90 传感器观测。校正模型和参数在评测这批图之前固定。另生成 48 张独立线卡，复测之前的 103 项输入，共 727 项。

每格为平均 PSNR（dB）与 SSIM。最后两列为 Calibrated 相对 Resolve 的 PSNR 严格胜场和逐场景配对差值的 95% 重采样区间，重采样 10,000 次。

| 条件 | Resolve | Precision | Inspect | Calibrated | 胜场 | 区间（dB） |
| --- | --- | --- | --- | --- | ---: | ---: |
| 清晰 | 42.771 / .97716 | 42.779 / .97728 | 42.776 / .97728 | 42.789 / .97733 | 110/144 | −0.004 至 0.037 |
| 带噪 | 37.610 / .94019 | 37.580 / .93999 | 37.123 / .93953 | 37.615 / .94098 | 98/144 | −0.049 至 0.056 |
| 叠加目标 | 36.382 / .93139 | 36.409 / .93164 | 36.128 / .93205 | 36.523 / .93364 | 120/144 | 0.092 至 0.191 |
| 行列条纹 | 36.030 / .92143 | 36.930 / .93526 | 36.571 / .93513 | 37.039 / .93694 | 139/144 | 0.852 至 1.174 |
| 独立线卡 | 32.445 / .96970 | 34.168 / .97866 | 34.168 / .97866 | 34.153 / .97857 | 38/48 | 1.005 至 2.350 |

**小目标配对误差。** 每景额外叠加 35 个冷热单点、双点或短线，有无目标的两帧使用相同噪声。按 255 灰阶，目标区 RMSE 为 Resolve 9.673、Precision 9.507、Inspect 9.199、Calibrated 9.153。Calibrated 对 Resolve 和 Precision 各有 141/144 张改善。与 Resolve 相比，平均降低 0.520，重采样区间为降低 0.475 至 0.565。目标外 RMSE 分别为 0.652、0.645、0.675、0.628。Calibrated 的信号增益为 0.845，仍低估强度。Inspect 为 0.881。

**细节、误报和代价。** 复测上一轮相同的 2D 靶标，每档每类 960 个窗口。低噪声时，4 和 5 个输出像素间距的双点，Inspect 命中 15.83% 和 88.54%，Calibrated 为 13.33% 和 85.94%。高噪声时分别为 2.60% 和 32.81%、2.50% 和 31.35%，单点和长椭圆误拆率均为 0.10% 和 1.88%。高噪声断线线心对比度，Inspect 为 88.71%，Calibrated 为 82.37%。引脚检出率为 94.68% 和 94.62%，空位未观察到误报。检查双点或判断是否断线时仍需对照原图。

**失败样本和适用范围。** 在 newnoisy_02875 上 Calibrated 比 Resolve 低 1.70 dB，建筑表面的小纹理明显比参考图平滑。同图叠加小目标后仍低 1.22 dB。旧 LLVIP 模糊组 50 张平均从 43.54 降到 43.29 dB。旧随机退化组 32 张从 38.57 升到 38.63 dB。清晰与一般噪声组区间跨零，尚无证据说明通用场景下稳定超过 Resolve。

**实拍。** 10 帧原始温度 CSV 均未参与训练。实拍 00000004 固定选区的引脚剖面标准差为 PFT TV 默认滤波 2.79、Inspect 15.95、Calibrated 12.10，右侧行均值标准差分别为 4.08、3.18、3.21。选区来自早先看图，不能证明真实引脚形状。实拍降至 40×30 再重建，Calibrated 为 33.839 dB，Resolve 为 33.844 dB。实拍没有配对的 360×270 真值。本工具只输出显示图，不将模型灰度作为测温数据，未改应用、录像或报警。

**速度。** RTX 5080 从归一化单帧输入到返回数组，717 个 120×90 输入，各模式跳过开头五次。中位数与 P95 分别为 Resolve 16.33 / 19.86 ms、Precision 23.41 / 28.92 ms、Inspect 23.43 / 29.05 ms、Calibrated 25.39 / 30.70 ms。含显卡传输，主机负载未锁定。未包含模型加载、采集、磁盘和 UI 开销。

## 原理与复现

沿用已训练的 Precision，新增两次训练共 24,000 步，均使用原 1,234 张 M3FD 训练图。请在对外发布前核查上游许可。

1. 整帧分类与退化估计基于 7,404 个裁片，在线加入模糊、像素噪声及行列偏移。训练 9,000 步，在旧验证组上选择 3,000 步，后续版本对部分清晰输入误判更多。原始图像任一维小于 64 像素时沿用旧判断。大图联合两次噪声估计，并对原判断为清晰的锐利纹理限制去噪强度。
2. 校正网络以 18,000 组训练裁片的候选重建学习预测误差，训练和选用 15,000 步。使用训练时两方向平均生成候选，每个位置利用原始采样与重建回采样的差值、局部细节和退化估计。推理时用四方向平均校正，归一化灰度残差限制在 ±0.06 以内。

仓库根目录运行，随附权重支持 CPU 或 CUDA，需 NumPy、OpenCV、PyTorch。输出文件必须不存在。

```powershell
$env:PYTHONPATH="$PWD/build/thermal-cuda-site;$PWD/tools/photo_ai"
python tools/sr_lab/upscale.py "<温度帧.temperature.csv>" calibrated.png --mode calibrated
python tools/sr_lab/upscale.py "<温度帧.temperature.csv>" inspect.png --mode inspect
python -m unittest discover -s tools/sr_lab
```

完整复现需 CUDA 和[第五轮数据与对照结果](SPATIAL_SR.md#复现)。最后一步输出 CSV、PNG 和对比页，`summary.csv` 逐行标明对比模型。清理 build 目录前请保存所需结果。

```powershell
python tools/sr_lab/frames6.py
python tools/sr_lab/compare6.py
python tools/sr_lab/targets6.py
python tools/sr_lab/report.py --calibrated
```

复训使用 `python tools/sr_lab/train_correction.py` 和 `python tools/sr_lab/train_gate.py`。检查点输出到 `build/sr6`，不覆盖仓库权重。将所选的 `correct_15000.pth` 和 `gate_3000.pth` 分别以 `correct.pth` 和 `gate.pth` 保存到单独文件夹，再传给 `CalibratedSR(device="cuda", weights=Path(...))` 即可复测自训结果。训练不保证逐位相同。

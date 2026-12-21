# 星象电路板模型

Android ARM64 正式版与预览版都使用 `board3x` 模型标识。默认优先 GPU，升级时保留用户已保存的处理器偏好。GPU 实时预览与相册使用 `board3x.tflite`，CPU 实时预览自动切换到新训练的 `tiny3x.tflite`，CPU 相册仍用精细模型。网络只生成显示灰度，不改测温数据。输入 120×90，输出 360×270。GPU 失败会切换到 CPU。

GitHub Actions 在上传 ARM64 分包和发布通用包前运行 `python3 tools/mobile_sr/check_apk.py <APK路径>`，检查两个模型的 SHA-256、无压缩存储和 ARM64 推理库。更换模型时同步更新脚本中对应的已验证摘要。云端无需安装训练依赖。

| 模式 | 推理 | 真机 P50 | P95 | 计时帧数 |
|---|---|---:|---:|---:|
| GPU 实时 | 原图与反相，各一次 | 9.83 ms | 13.65 ms | 500 |
| GPU 照片 | 两种极性再各加一次旋转 180° | 27.63 ms | 28.63 ms | 100 |
| CPU 实时 | 轻量模型一次 | 14.00 ms | 14.07 ms | 500 |

在 2510DRK44C、API 36 上用独立 benchmark APK 调用应用相同的 `SrEngine`，每档预热 10 次，计时包括极性和方向变换、缓冲区写入、推理、结果读回、裁限及均值。一次变换只处理当前帧。GPU 有 94/94 节点委托给 OpenCL。相对主机 LiteRT，同一合成信号的最大归一化误差为实时 0.001407、照片 0.001408。未测试整机摄像头到屏幕的帧率、长时间降频及 CPU 照片延迟。调试构建耗时更高，禁止直接拿调试版四次推理计时和 benchmark 实时两次推理比较来推断模型提速比。

## 画质

电脑基准是 Calibrated 精细模式。使用相同输入对比主机 LiteRT 导出模型。PSNR 按帧计算后在组内平均，单位 dB。外部图像取自桌面实验的第六轮验证集，去除 3 像素边缘。训练时多次查看过这些验证结果。

| 组别 | 样本数 | 电脑精细 | 手机实时 GPU | 手机照片 |
|---|---:|---:|---:|---:|
| 模糊加噪 | 144 | 37.615 | 37.702 | 37.724 |
| 小目标 | 144 | 36.523 | 36.545 | 36.566 |
| 仅面积降采样 | 144 | 42.789 | 42.835 | 42.857 |
| 行列条纹 | 144 | 37.039 | 37.093 | 37.115 |
| 线对 | 48 | 34.153 | 36.246 | 36.341 |
| 模拟电路板 | 80 | 44.605 | 46.545 | 46.762 |
| 模拟电路板加噪 | 80 | 39.917 | 40.438 | 40.515 |
| 上述合计 | 784 | 38.995 | 39.413 | 39.465 |
| 星象实拍照片代理测试 | 10 | 32.248 | 32.960 | 32.978 |
| 其中板卡 02–06 | 5 | 31.382 | 31.466 | 31.478 |
| 星象录像代理测试 | 75 | 34.603 | 34.641 | 34.660 |

784 组里，手机实时与照片的单图 PSNR 分别有 458 和 487 组高于电脑，平均 SSIM 依次为 0.95771、0.95792，电脑为 0.95722。部分分组的 SSIM 低于电脑。星象原始温度场没有实拍高分辨率真值。代理测试将星象温度场降到 40×30，右侧和下侧反射填充到 120×90 后，三种方法都运行整帧模型。仅在左上复原区域内裁边 9 像素计分。用同一低分辨率温度范围转换参考和输出。与旧轻量模型实验的复制边界、原图温差归一化指标不可直接混比。录像帧经过精确去重，仍存在时间相关性。

在 160 组模拟板卡中，实时与照片各有 144 和 146 组的 PSNR 高于电脑。实时最差的加噪板卡仍低 2.06 dB。星象板卡 5 张有 4 张在两种模式下都超过电脑，04 的实时结果低 0.25 dB。录像 75 帧只有 22 帧实时、28 帧照片超过电脑。录像的平均 SSIM 为电脑 0.84937、实时 0.84839、照片 0.84866。录像实时 PSNR 差值的中位数为 −0.060 dB，均值为 +0.038 dB。不能把平均分的提升解释为逐帧领先。以上画质数字来自主机 FP32，真机 GPU 仅对合成输入做了数值比对与测速。

额外检查采用独立种子 287019 的模拟电路板，每档 120 组。边缘掩膜为参考图归一化 Sobel 梯度模长大于 0.025 的区域。下表按 255 灰阶计 RMSE，越低越好。

| 组别 | 电脑精细 | 手机实时 | 手机照片 |
|---|---:|---:|---:|
| 干净边缘 | 4.04 | 3.19 | 3.11 |
| 模糊加噪边缘 | 6.68 | 6.19 | 6.14 |

另外在 5 张星象板卡原生背景上做了 60 组已知信号的成对注入测试。背景保持不变，输入差是已知焊盘图案经光学模糊和面积采样后的结果。比较两次输出之差与原信号，目标区 RMSE 为电脑 5.30、实时 5.19、照片 5.17，目标外分别为 0.51、0.53、0.52。重建的低对比度焊点可能存在少量信号外溢，不能据此判定电气通断。额外两项使用训练权重通过 PyTorch 验证。

## 权重与复现

最终网络由 17 个残差块、局部差分输入、行列均值特征与全局噪声条件分支组成。训练时含 748,602 个参数，导出时移除只用于分类监督的 49 个，保留 748,553 个。FP32 模型 3,010,324 字节。SHA-256 为 `63dd78f1b3d692fcdf377d323206115948588ffdec73e3c467b7d09a5bef8e00`。保留精细与轻量两套权重，方便继续训练。公开分发前需核对 M3FD 数据的授权范围。

按 [README](README.md) 准备依赖及第六轮数据。在根目录运行。导出和真机测速不需要用户的照片。复现评估时，`$photos` 是星象 10 张 CSV 的目录，`$testClip` 为独立测试录像。02–06 的板卡分组仅适用于本次照片顺序。

```powershell
$d = "build/mobile-v2"
New-Item -ItemType Directory -Force $d
Copy-Item tools/mobile_sr/weights/board3x.pth $d
python tools/mobile_sr/export_mobile.py "$d/board3x.pth" --probe build/mobile-sr/assets
python tools/mobile_sr/compare_board.py $photos $testClip "$d/board3x.tflite" --prepare
python tools/mobile_sr/compare_board.py $photos $testClip "$d/board3x.tflite" --realtime
python tools/mobile_sr/compare_board.py $photos $testClip "$d/board3x.pth" --holdout
android/gradlew.bat -p tools/mobile_sr/android assembleBenchmark
adb install -r tools/mobile_sr/android/build/outputs/apk/benchmark/ThermalSrProbe-benchmark.apk
adb shell am start -S -n studio.thermal.srprobe/.Probe --ez engine true --ei frames 500
adb logcat -s ThermalSR:I tflite:I
```

以下是所选权重的训练路径，`$staticClip` 是独立的星象静态录像，从中提取噪声差分。请在干净的缓存目录中运行，GPU 训练可能存在数值差异。阶段依次增加引脚、扩大视野、加入不同退化和线条、加入传感器纹理、转换到普通卷积。

```powershell
$t = "tools/mobile_sr/train_board.py"
python $t --sensor $staticClip
python $t --sensor $staticClip --parent "$d/board_32000.pth" --tune --tag pins --steps 20000 --lr 0.00017
python $t --sensor $staticClip --parent "$d/pins_20000.pth" --full --tag full --steps 16000 --lr 0.000125
python $t --sensor $staticClip --parent "$d/full_16000.pth" --precise --tag pcb --steps 24000 --lr 0.000105
python $t --sensor $staticClip --parent "$d/pcb_24000.pth" --refine --tag trace --steps 20000 --lr 0.000095
python $t --sensor $staticClip --parent "$d/trace_20000.pth" --refine --adapt detail --tag detail --steps 20000 --lr 0.000062
python $t --sensor $staticClip --parent "$d/detail_20000.pth" --refine --adapt detail --dense --tag dense --steps 16000 --lr 0.000085
```

## 星象场景再训练

在 dense 权重上分别训练热成像纹理和行列噪声，之后再加入连续温区和窄边缘。训练中的噪声取自静态片段相邻帧差分，未将计分的照片和录像作为训练目标。这里的权重融合仅在离线阶段执行，模型参数量及手机推理次数保持不变。`blend_board.py` 的比例指第二个文件在输出中所占的权重，输出路径应当为空。仅适合同一初始模型派生的相同结构。

```powershell
$b = "tools/mobile_sr/blend_board.py"
python $t --sensor $staticClip --parent "$d/dense_16000.pth" --refine --adapt thermal --tag thermal --steps 12000 --lr 0.00004
python $b "$d/dense_16000.pth" "$d/thermal_12000.pth" 0.40 "$d/blend40.pth"
python $t --sensor $staticClip --parent "$d/blend40.pth" --refine --adapt balanced --tag balanced --steps 16000 --lr 0.000045
python $b "$d/balanced_16000.pth" "$d/thermal_12000.pth" 0.40 "$d/cross40.pth"
python $t --sensor $staticClip --parent "$d/cross40.pth" --refine --adapt surface --tag surface --steps 12000 --lr 0.00004
python $b "$d/surface_12000.pth" "$d/thermal_12000.pth" 0.20 "$d/ss20.pth"
python $t --sensor $staticClip --parent "$d/ss20.pth" --refine --adapt boundary --tag boundary --steps 12000 --lr 0.000035
python $b "$d/boundary_4000.pth" "$d/boundary_12000.pth" 0.50 "$d/edge50.pth"
python $t --sensor $staticClip --parent "$d/edge50.pth" --refine --adapt routing --tag routing --steps 12000 --lr 0.00003
python $b "$d/routing_12000.pth" "$d/thermal_12000.pth" 0.25 "$d/rt25.pth"
python $t --sensor $staticClip --parent "$d/rt25.pth" --refine --adapt joint --tag joint --steps 12000 --lr 0.000028
```

最后选择 `joint_12000.pth`。训练图按连续走线的局部坐标确定引脚位置，让走线在折弯后仍关联到原来的引脚。加入热扩散宽度变化、含行噪声的焊盘和弱对比背景。训练中的模拟板卡生成器与验证集生成器不同。开发时查看过默认种子的附加验证结果。

冻结权重后，再用不同随机种子生成 240 组板卡和 60 组注入信号。新布局采用相同生成器，背景仍来自同一组照片。这是对布局变化的复测，不能替代新增硬件实拍。以下命令会重写 `holdout.csv` 和 `paired.csv`，需要比较时先保留前一组文件。

```powershell
python tools/mobile_sr/compare_board.py $photos $testClip "$d/board3x.pth" --holdout --board-seed 903157 --signal-seed 601243
```

| 新布局指标 | 电脑精细 | 手机实时 | 手机照片 |
|---|---:|---:|---:|
| 干净板卡 PSNR | 45.162 | 46.996 | 47.217 |
| 加噪板卡 PSNR | 40.056 | 40.680 | 40.769 |
| 干净边缘 RMSE | 4.172 | 3.364 | 3.294 |
| 加噪边缘 RMSE | 6.953 | 6.422 | 6.367 |
| 注入目标区 RMSE | 5.319 | 5.200 | 5.189 |
| 注入目标外 RMSE | 0.517 | 0.524 | 0.511 |

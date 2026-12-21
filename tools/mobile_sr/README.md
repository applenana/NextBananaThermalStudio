# 手机热成像 3× 超分

**当前版本**的 GPU 实时预览和照片使用 [电路板精细模型](BOARD.md)，文件为 `android/app/src/main/assets/board3x.tflite`。CPU 实时回退使用下述星象轻量模型 `tiny3x.tflite`。无已存偏好时优先使用 GPU。

输入为 120×90 单通道原始温度场逐帧归一化结果，输出为 360×270 显示灰度。双边滤波与手动色阶不再预先作用于模型输入。普通渲染仍负责测温、温度范围、图例，超分后再映射到显示范围。平坦帧直接返回普通渲染。

## CPU 实时轻量模型

网络在原始网格上拼接灰度、3×3 和 7×7 的局部高频分量，经过 9 层卷积、残差相加和 DepthToSpace。24 个隐藏通道，39,081 个参数，每帧卷积约 4.20 亿次乘加。FP32 模型 159,652 字节，SHA-256 为 `95cd84678a38ce042f8a4623c46e6be25e6f8f63dff9a7aa66fa012d101db590`。已核对包含边缘、脉冲和常量在内的五组输入，主机 LiteRT 与 PyTorch 最大绝对差小于 0.000002。

## 验证结果

以旧手机模型为基线。外部数据按[第六轮实验](../sr_lab/CALIBRATED_SR.md)准备。用同一份浮点输入运行导出的 LiteRT，逐图计算裁掉三像素边缘的 PSNR，单位 dB。144 张未参加训练的 M3FD 红外图各派生四种输入，另有 48 个条纹图案。开发中检查过这些结果，非盲测。桌面列沿用同样本的 Calibrated 输出。

| 输入 | 旧手机 | 热点训练后 | 星象微调后 | 桌面 |
|---|---:|---:|---:|---:|
| 模糊加噪 | 33.10 | 36.63 | 36.62 | 37.62 |
| 叠加小目标 | 32.49 | 35.64 | 35.64 | 36.52 |
| 仅面积降采样 | 38.32 | 40.25 | 40.27 | 42.79 |
| 行列条纹 | 32.39 | 35.64 | 35.68 | 37.04 |
| 线对图案 | 27.90 | 31.66 | 31.67 | 34.15 |

整图平均 33.51 → 36.60 dB，624 组均提升。裁边后 619 组提升，5 组干净场景下降，最差 −0.32 dB。裁边 SSIM 均值 0.8581 → 0.9371。比较同背景同噪声、有无小目标两次输出之差，目标区域 RMSE 从 11.51 降到 9.84，目标外从 0.45 升到 0.58，按 255 灰阶计。模型仍可能产生伪点或合并小目标。

用 `targets4.py` 测试随机方向冷热双峰，每类每档 800 个样本。噪声标准差 0.008、间距 5/6 输出像素时，正确分辨率从 31.38% / 77.12% 升到 52.38% / 95.00%。噪声 0.018 时变为 28.75% / 55.12% → 25.75% / 58.38%。强噪声空白误报率为旧版 68.88%、热点训练后 1.00%、星象微调后 2.62%。间距 4 像素时三者都很难分辨。

### 星象实拍

训练只从一段窄温差录像提取相邻不同帧的标准化差分，去除整体漂移，保留行列噪声。80 帧去重后为 45 帧。另一段录像 252 帧去重后为 75 帧，用于验证，另用一套 10 张 CSV，未重复计算同一批照片的不同校准导出。连续帧相互关联。未提交录像、照片及其元数据。

实拍没有 360×270 参考图。以下是 120×90 降至 40×30、右下复制边界补齐网络输入、复原后只计原区域并裁边 9 像素的代理 PSNR。双边滤波列模拟两个 sigma 均为 1.5 的情况。加噪压力测试在归一化低分辨率照片上添加标准差 0.03 的像素噪声与 0.02 的行噪声。该项只比较未滤波输入。

| 样本 | 旧版加双边 | 旧版原始 | 热点训练后 | 星象微调后 | 继续强化去斑 |
|---|---:|---:|---:|---:|---:|
| 10 张照片 | 30.36 | 32.59 | 32.78 | 32.84 | 32.67 |
| 75 帧录像 | 31.85 | 33.31 | 34.62 | 34.63 | 34.46 |
| 照片加噪 | — | 27.71 | 28.64 | 29.66 | 29.59 |

强化去斑使低温差平坦区更干净，但照片和录像分数都下降。另试了两组权重之间 25%、50%、75% 线性插值，未改善两项分数。最终选用星象微调 16,000 步的权重。

## 本地复现

在仓库根目录运行。使用 Python 3.13、NumPy、OpenCV、PyTorch、flatbuffers 和 ai-edge-litert 2.3.0。训练需要支持 BF16 和 CUDA Graph 的 GPU。先按上面的第六轮说明准备数据。训练从 1,234 张图取 27,148 个裁块，叠加线条、栅格、小目标和噪声。缓存存放在 `build/mobile-v2`，更换数据时请换用干净的缓存目录。GPU 训练不保证逐位相同，随附检查点可直接导出。公开分发前需要核对训练数据的许可条件。

```powershell
$dir = "build/mobile-v2"
New-Item -ItemType Directory -Force $dir
Copy-Item tools/mobile_sr/weights/star3x.pth $dir
python tools/mobile_sr/export_mobile.py "$dir/star3x.pth" --probe build/mobile-sr/assets
python -c "import pathlib,subprocess; pathlib.Path('build/mobile-v2/old.tflite').write_bytes(subprocess.check_output(['git','show','a00cec5:android/app/src/main/assets/tiny3x.tflite']))"
python tools/mobile_sr/evaluate_mobile.py "$dir/old.tflite" "$dir/star3x.tflite" --split sr6 --targets --output "$dir/metrics.csv"
```

复测自己的数据可在最后一行追加 `--temperature-dir <CSV目录> --video <验证录像.btpkg>`。脚本还报告末六个不同帧在固定色阶下的相邻帧差标准差，只有静止场景可用来观察闪烁。完整训练按顺序执行以下命令，`$staticClip` 指向单独的星象静态 BTPK v2 录像。

```powershell
python tools/mobile_sr/train_mobile.py --width 24 --depth 9 --steps 20000
python tools/mobile_sr/train_mobile.py --width 24 --depth 9 --steps 16000 --parent "$dir/m24x9_20000.pth"
python tools/mobile_sr/train_mobile.py --width 24 --depth 9 --steps 24000 --peaks --parent "$dir/d24x9_16000.pth"
python tools/mobile_sr/train_mobile.py --width 24 --depth 9 --steps 16000 --peaks --parent "$dir/p24x9_24000.pth" --sensor $staticClip
python tools/mobile_sr/export_mobile.py "$dir/s24x9_16000.pth"
```

## 手机测试

2510DRK44C（Android API 36），10 次预热后重复合成信号 1,000 帧，计入写入、推理和读回。星象版 GPU P50/P95 为 1.07/1.31 ms，CPU 为 13.89/13.99 ms。GPU 初始化 245.3 ms，OpenCL 委托覆盖全部 16 个节点，对 PyTorch 最大绝对偏差 0.001676。旧版 GPU 为 0.86/1.10 ms，CPU 为 0.45/0.51 ms。该测试不包含 USB、Flutter 渲染或长时间运行时的降频。

测速 APK 独立运行。生成上面的探针资源后执行以下命令。根目录只需合成输入和参考输出，不需要个人数据。取消 `--ez mainOnly true` 可依次测试资源子目录中的模型，需用同一输入为各模型生成 `reference.f32`。

```powershell
android/gradlew.bat -p tools/mobile_sr/android assembleDebug
adb install -r tools/mobile_sr/android/build/outputs/apk/debug/ThermalSrProbe-debug.apk
adb shell am start -S -n studio.thermal.srprobe/.Probe --ei frames 1000 --ez mainOnly true
adb logcat -s ThermalSR:I tflite:I
```

没有配置发布签名时，可在当前 PowerShell 进程设置 `$env:BANANA_SR_PREVIEW="1"`，再执行 `flutter build apk --release --split-per-abi --target-platform android-arm64`。检查输出包名为 `com.applenana.banana_thermal.srpreview` 后再安装。该预览包为本地调试签名。正常签名发布不加后缀。

## 历史实验

Standalone ARM64 Android probe, independent of the Flutter release. No camera, USB device, service or Internet connection required on the phone. The debug APK contains one normalized sample and its expected output. Use non-sensitive samples if sharing the APK.

### Legacy LiteRT experiment

From the repository root on Windows, using a disposable Python environment:

```powershell
py -3.14 -m venv build/mobile-lite-env
build/mobile-lite-env/Scripts/python -m pip install ai-edge-litert==2.3.0 flatbuffers
build/mobile-lite-env/Scripts/python tools/mobile_sr/tiny3x.py <sample-directory> build/mobile-sr/assets
android/gradlew.bat -p tools/mobile_sr/android assembleDebug
adb install -r tools/mobile_sr/android/build/outputs/apk/debug/ThermalSrProbe-debug.apk
adb shell am start -n studio.thermal.srprobe/.Probe
adb logcat -s ThermalSR:I
```

Set ANDROID_HOME to the SDK; build with JDK 17 and Android platform 36. Run on API 24+ ARM64. Open **Thermal SR Probe** to run the benchmark. Both runs reuse the compiled model and buffers, with ten warm-ups and 100 timed samples. Timings include input write, invocation and synchronized output readback; they exclude UI, USB, warm-up and measurement processing. CPU and GPU requests run separately: a failed request is shown, not silently retried under the other label. A successful GPU request does not prove full GPU placement; check device delegate logs and compare latency and numeric error. Repeat under sustained load before enabling live SR.

Input CSVs have columns `x,y,temperature_c` and one complete 120x90 frame each. Each is min-max normalized independently. The two last unique frames in filename order are reserved for validation. The others are reduced by 3x3 area averaging and used to fit a 1x1 output convolution following fixed 3x3 edge filters and ReLU. DepthToSpace produces 3x gray output. The final graph is FP32, 2,248 bytes. It has no learned temperature calibration.

On six distinct local captures (four training, two held out), the 40x30 -> 120x90 surrogate test measured 34.64 and 29.71 dB PSNR versus 34.89 and 29.76 dB for bicubic. This is not ground truth at 360x270. Both native-size host LiteRT/XNNPACK results matched the independent NumPy calculation (max absolute error 0). This model is for testing the runtime; it does not establish a quality advantage.

## PFT export

Use a separate environment, a directory containing the two Windows checkpoint files and manifest, and the checked-in engine. Activate the environment so its bundled flatc launcher is on PATH:

```powershell
py -3.14 -m venv build/mobile-sr-env
build/mobile-sr-env/Scripts/Activate.ps1
python -m pip install executorch==1.6.0
python tools/mobile_sr/probe_pft.py <weights-directory> build/mobile-sr/tv.pt2
python tools/mobile_sr/probe_pft.py <weights-directory> build/mobile-sr/tv-xnnpack.pte --backend xnnpack --verify-pte build/mobile-sr/assets/input.f32
python tools/mobile_sr/probe_pft.py <weights-directory> build/mobile-sr/tv-vulkan.pte --backend vulkan
```

The probe is fixed to 120x90, including symmetric padding, luminance and 3x cropping. The exported PyTorch graph passed eager comparison on a deterministic input. On this Windows host (torch 2.15.0, ExecuTorch 1.6.0), Vulkan lowering failed inside FuseBatchNormPass with mismatched FakeTensorModes. This is a compiler failure, not evidence that a phone lacks Vulkan. PFT is not packaged inside the LiteRT benchmark APK.

XNNPACK compiled a 62,433,516-byte PTE and the host runtime loaded it. Executing the real frame failed at instruction 0:902, aten::alias_copy.out, with incompatible tensor dimension orders (error 0x12). No PTE latency or output-equivalence result is available.

The separate LiteRT probe was verified on a 2510DRK44C (API 36). Its screen showed the bundled 120x90 frame and the 360x270 output read from the requested GPU run. In that launch, CPU and GPU requests took 0.65 and 0.73 ms at P50, respectively. These are single-frame benchmark timings, not live camera frame rates.

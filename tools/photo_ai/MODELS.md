# Windows 热成像 AI 超分 3×

本地单通道推理仅增强显示。测温、测点和温标仍取原始测量链路。支持每边最多 341 像素的输入。
Windows 按需安装到 `%LOCALAPPDATA%\BananaThermalStudio\ai\photo_ai_v2`，也可放在程序旁的 `photo_ai`。
旧版 PFT 运行包不兼容，升级时保留原目录。Android 继续使用独立轻量模型。

| 模式 | 适用场景 |
| --- | --- |
| Calibrated 实时 | 投屏默认，与 Tiny1B 相同，预测和修正省去翻转平均 |
| Calibrated 精细 | 照片默认，第六轮噪声分类与残差修正，保留翻转平均 |
| Inspect 细节 | 第五轮局部增强，适合检查小目标，可能放大噪声 |

网络和 13 份权重来自仓库 `tools/sr_lab`。准备、打包和启动 worker 时校验 SHA-256，
加载使用 `weights_only=True`。CUDA 使用训练时的混合精度策略，CPU 使用 FP32。
复现说明见仓库 `tools/sr_lab/CALIBRATED_SR.md` 和 `SPATIAL_SR.md`。
上游训练数据（含 M3FD、VIVID++）的授权范围尚未逐项确认，公开发布或商用前请核查。
Python 和依赖包保留各自的许可证。

## 本地准备

使用 Windows Python 3.13，在仓库根目录执行以下命令。可用 `--runtime-site` 指定兼容的本地依赖目录。
CPU 测试可选 `--backend cpu`，正式分卷使用 CUDA 运行包。

```powershell
python tools/photo_ai/runtime_files.py
python tools/photo_ai/prepare_runtime.py --backend cuda --output build/photo-ai-runtime
$env:THERMAL_AI_RUNTIME = (Resolve-Path build/photo-ai-runtime).Path
& build/photo-ai-runtime/python/python.exe -I build/photo-ai-runtime/check_runtime.py
```

发布工作流在数字版本标签上执行 CPU 推理自检、ZIP64 分卷、生成清单并将其摘要写入对应的 Windows 程序。
运行包单独下载，安装时校验分卷并在临时目录通过推理自检后再切换。

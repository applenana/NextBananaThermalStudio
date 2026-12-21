import 'dart:io';

enum PhotoAiModel {
  calibratedLive('calibrated_live', 'Calibrated · 实时', [3]),
  calibrated('calibrated', 'Calibrated · 精细', [3]),
  inspect('inspect', 'Inspect · 细节', [3]),
  mobile3x('tiny3x', '热像 CNN · 手机', [3]);

  static const windowsModels = [calibratedLive, calibrated, inspect];
  static List<PhotoAiModel> get platformModels =>
      Platform.isAndroid ? const [mobile3x] : windowsModels;
  static PhotoAiModel get platformDefault =>
      Platform.isAndroid ? mobile3x : calibrated;
  static PhotoAiModel get realtimeDefault =>
      Platform.isAndroid ? mobile3x : calibratedLive;

  final String id, label;
  final List<int> scales;
  const PhotoAiModel(this.id, this.label, this.scales);
  String get inputLimit => this == mobile3x ? '输入须为 120×90' : '输出每边最多 1024';
  String get description => switch (this) {
    mobile3x => '针对电路板走线和小热点训练。照片与 GPU 预览使用精细模型，CPU 预览使用轻量模型。仅增强显示。',
    calibratedLive => '保留噪声识别和细节修正，减少翻转推理以提高帧率。',
    calibrated => '多方向推理后取平均，适合静态热像和精细观察。',
    inspect => '增强小目标和局部纹理，可能同时放大噪声。',
  };

  bool supports(int width, int height, int scale) =>
      scales.contains(scale) &&
      (this != mobile3x || (width == 120 && height == 90)) &&
      width > 0 &&
      height > 0 &&
      width * scale <= 1024 &&
      height * scale <= 1024;
}

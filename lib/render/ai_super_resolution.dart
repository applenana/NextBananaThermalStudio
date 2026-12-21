import 'dart:isolate';
import 'dart:typed_data';
import '../fusion/fusion.dart';
import 'render_params.dart';
import 'render_pipeline.dart';
import 'photo_ai_model.dart';
import 'mobile_ai_backend.dart';
import 'photo_ai_runtime.dart';
import 'photo_ai_progress.dart';

/// Only replaces display RGB. Temperature buffers, ranges and color legend
/// belong to the ordinary render path and never depend on inferred values.
RenderedFrame applyAiDisplay(
  RenderedFrame measured,
  Float32List enhanced,
  RenderParams params, {
  (double, double)? sourceRange,
  Uint8List? visibleRgb,
  int visibleW = 0,
  int visibleH = 0,
}) {
  if (enhanced.length != measured.width * measured.height ||
      enhanced.any((v) => !v.isFinite || v < 0 || v > 1)) {
    throw const FormatException('AI 超分输出无效');
  }
  final (low, high) = sourceRange ?? (measured.tMin, measured.tMax);
  var display = enhanced;
  if (low != measured.tMin || high != measured.tMax) {
    // MethodChannel may return a read-only Float32List. Only allocate when
    // filtering, interpolation or manual clipping changed the display range.
    display = Float32List(enhanced.length);
    final span = measured.tMax - measured.tMin;
    final divisor = span.abs() < 1e-6 ? 1.0 : span;
    for (int i = 0; i < enhanced.length; i++) {
      display[i] =
          ((low - measured.tMin + enhanced[i] * (high - low)) / divisor).clamp(
            0.0,
            1.0,
          );
    }
  }
  var rgb = colorize(
    normalized: display,
    width: measured.width,
    height: measured.height,
    colormapName: params.colormapName,
    mappingCurve: params.mappingCurve,
    useCustomColors: params.useCustomColors,
    coldColor: params.coldColor,
    midColor: params.midColor,
    hotColor: params.hotColor,
  );
  if (visibleRgb != null &&
      visibleW > 0 &&
      visibleH > 0 &&
      params.fusion.mode != FusionMode.off) {
    rgb = fuse(
      thermalRgb: rgb,
      tw: measured.width,
      th: measured.height,
      visibleRgb: visibleRgb,
      vw: visibleW,
      vh: visibleH,
      params: params.fusion,
    );
  }
  return RenderedFrame(
    rgb: rgb,
    width: measured.width,
    height: measured.height,
    normalizedField: measured.normalizedField,
    temperatureField: measured.temperatureField,
    tMin: measured.tMin,
    tMax: measured.tMax,
    thermalColorScaleRgb: measured.thermalColorScaleRgb,
    hasFiniteTemperatureData: measured.hasFiniteTemperatureData,
  );
}

class PhotoRenderInput {
  final Float32List temperatures;
  final int width, height;
  final RenderParams params;
  final Uint8List? visibleRgb;
  final int visibleW, visibleH;
  final double? min, max;
  final int aiScale;
  final PhotoAiModel aiModel;
  final MobileAiBackend backend;
  const PhotoRenderInput({
    required this.temperatures,
    required this.width,
    required this.height,
    required this.params,
    this.visibleRgb,
    this.visibleW = 0,
    this.visibleH = 0,
    this.min,
    this.max,
    this.aiScale = 3,
    this.aiModel = PhotoAiModel.calibrated,
    this.backend = MobileAiBackend.cpu,
  });

  PhotoRenderInput withAiScale(
    int scale, {
    PhotoAiModel? model,
    MobileAiBackend? preferred,
  }) => PhotoRenderInput(
    temperatures: temperatures,
    width: width,
    height: height,
    params: params,
    visibleRgb: visibleRgb,
    visibleW: visibleW,
    visibleH: visibleH,
    min: min,
    max: max,
    aiScale: scale,
    aiModel: model ?? aiModel,
    backend: preferred ?? backend,
  );

  bool get supportsAiScale => aiModel.supports(
    width,
    params.thermalView.enabled &&
            params.thermalView.restoresMlxSquareChain &&
            width == 32 &&
            height == 24
        ? 32
        : height,
    aiScale,
  );

  RenderedFrame render({int? scale}) => renderPipeline(
    thermalFrame: temperatures,
    srcW: width,
    srcH: height,
    params: scale == null ? params : params.copyWith(upsampleScale: scale),
    visibleRgb: visibleRgb,
    visibleW: visibleW,
    visibleH: visibleH,
    minOverride: min,
    maxOverride: max,
  );

  // Both networks learn denoising from native samples. Filtering here erases
  // small targets. The display range is applied later by applyAiDisplay.
  RenderedFrame renderModelInput() => renderPipeline(
    thermalFrame: temperatures,
    srcW: width,
    srcH: height,
    params: params.copyWith(
      upsampleScale: 1,
      fusion: const FusionParams(),
      bilateralEnabled: false,
    ),
  );

  (RenderedFrame, RenderedFrame) _prepareAi() =>
      (render(scale: aiScale), renderModelInput());

  Future<RenderedFrame> enhanceAsync({
    PhotoAiProgressCallback? onProgress,
    bool realtime = false,
  }) async {
    if (!supportsAiScale) throw const FormatException('当前照片不支持此模型倍率');
    final prepareClock = Stopwatch()..start();
    onProgress?.call(const PhotoAiProgress('preprocess'));
    final (measured, source) = await Isolate.run(_prepareAi);
    prepareClock.stop();
    if (aiModel == PhotoAiModel.mobile3x &&
        (!source.hasFiniteTemperatureData ||
            source.tMax - source.tMin < 1e-6)) {
      onProgress?.call(
        PhotoAiProgress(
          'complete',
          prepareMs: prepareClock.elapsedMilliseconds,
        ),
      );
      return measured;
    }
    PhotoAiProgress? latest;
    final enhanced = await PhotoAiRuntime.shared.infer(
      aiModel,
      source.normalizedField,
      source.width,
      source.height,
      backend: backend,
      realtime: realtime,
      onProgress: (progress) {
        latest = progress;
        onProgress?.call(progress);
      },
    );
    final colorClock = Stopwatch()..start();
    onProgress?.call(
      PhotoAiProgress(
        'coloring',
        device: latest?.device,
        fallback: latest?.fallback,
      ),
    );
    final result = await Isolate.run(
      _AiColorTask(this, measured, enhanced, source.tMin, source.tMax).run,
    );
    colorClock.stop();
    onProgress?.call(
      PhotoAiProgress(
        'complete',
        device: latest?.device,
        fallback: latest?.fallback,
        prepareMs: prepareClock.elapsedMilliseconds,
        requestMs: latest?.requestMs,
        modelLoadMs: latest?.modelLoadMs,
        modelInferenceMs: latest?.modelInferenceMs,
        colorMs: colorClock.elapsedMilliseconds,
      ),
    );
    return result;
  }
}

// A value-only task prevents the UI progress callback being captured by an isolate.
class _AiColorTask {
  final PhotoRenderInput input;
  final RenderedFrame measured;
  final Float32List enhanced;
  final double low, high;
  const _AiColorTask(
    this.input,
    this.measured,
    this.enhanced,
    this.low,
    this.high,
  );
  RenderedFrame run() {
    return applyAiDisplay(
      measured,
      enhanced,
      input.params,
      sourceRange: (low, high),
      visibleRgb: input.visibleRgb,
      visibleW: input.visibleW,
      visibleH: input.visibleH,
    );
  }
}

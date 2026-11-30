import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../starthermal/nuc_preview.dart';
import 'starthermal_calibration_layout.dart';
import 'starthermal_calibration_preview.dart';

class StarThermalNucLivePreview extends StatelessWidget {
  const StarThermalNucLivePreview({
    super.key,
    required this.preview,
    required this.active,
    required this.stopping,
    required this.editable,
    required this.previewHeight,
    required this.onStart,
    required this.onStop,
  });
  final ValueListenable<NucPreviewFrame?> preview;
  final bool active, stopping, editable;
  final double previewHeight;
  final VoidCallback onStart, onStop;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('NUC 效果实时对比', style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: 8),
      const Text(
        '同一帧、同一快门参考、同一灰度范围。启动时自动采集 12 帧快门参考；仅在上位机计算，不写入模组。显示相对 AD 信号，并非摄氏温度。',
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 12,
        runSpacing: 8,
        children: [
          FilledButton.tonalIcon(
            onPressed: editable && !active ? onStart : null,
            icon: const Icon(Icons.play_arrow_rounded),
            label: const Text('开始实时预览'),
          ),
          OutlinedButton.icon(
            onPressed: active && !stopping ? onStop : null,
            icon: const Icon(Icons.stop_rounded),
            label: Text(stopping ? '正在停止…' : '停止预览'),
          ),
        ],
      ),
      const SizedBox(height: 12),
      ValueListenableBuilder<NucPreviewFrame?>(
        valueListenable: preview,
        builder: (context, frame, _) {
          final status = stopping
              ? '正在停止；画面不再更新'
              : active
              ? frame == null
                    ? '正在准备快门参考与实时数据…'
                    : '实时预览 · 第 ${frame.number} 帧'
              : frame == null
              ? '计算增益后，启动预览查看实际场景的校正效果'
              : '预览已停止 · 以下为最后一帧';
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(status, style: Theme.of(context).textTheme.labelLarge),
              if (frame != null) ...[
                const SizedBox(height: 4),
                Text(
                  'FPA ${frame.fpa.toStringAsFixed(2)}°C · 当前 K 图 ${frame.map} · 共享灰度范围 ${frame.low.toStringAsFixed(0)}–${frame.high.toStringAsFixed(0)} AD',
                ),
                const SizedBox(height: 12),
                LayoutBuilder(
                  builder: (context, size) {
                    final scale =
                        MediaQuery.textScalerOf(context).scale(14) / 14;
                    final columns = size.maxWidth >= 900 * scale
                        ? 3
                        : size.maxWidth >= 580 * scale
                        ? 2
                        : 1;
                    final width =
                        (size.maxWidth - (columns - 1) * 12) / columns;
                    return Wrap(
                      spacing: 12,
                      runSpacing: 16,
                      children: [
                        for (var i = 0; i < 3; i++)
                          SizedBox(
                            width: width,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  [
                                    '新 NUC · 本地计算',
                                    '设备当前 K 图 ${frame.map}',
                                    '仅减快门 · 无增益校正',
                                  ][i],
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 8),
                                RepaintBoundary(
                                  child: CalibrationPreviewBox(
                                    height: math.min(previewHeight, 300),
                                    child: StarThermalCalibrationPreview(
                                      values: frame.planes[i],
                                      displayLow: frame.low,
                                      displayHigh: frame.high,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ],
          );
        },
      ),
      const SizedBox(height: 12),
      const Text(
        '建议对准均匀目标观察残余条纹和斑点，再查看实际场景。设备当前 K 图随 FPA 温度自动切换，请尽量保持 FPA 稳定。预览帧率取决于串口速度；停止后才能重新采集、计算或写入。',
      ),
    ],
  );
}

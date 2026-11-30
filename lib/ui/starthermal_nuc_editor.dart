import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../starthermal/calibration_service.dart';
import 'starthermal_calibration_preview.dart';
import 'starthermal_calibration_layout.dart';

/// Two-reference workflow, independent of the bad-pixel inspection workspace.
class StarThermalNucEditor extends StatefulWidget {
  const StarThermalNucEditor({
    super.key,
    required this.editable,
    required this.previewHeight,
    required this.low,
    required this.high,
    required this.gains,
    required this.map,
    required this.mapCount,
    required this.onCapture,
    required this.onCalculate,
    required this.onMapChanged,
    required this.onWrite,
  });
  final bool editable;
  final double previewHeight;
  final NucReference? low, high;
  final List<int>? gains;
  final int map, mapCount;
  final Future<void> Function(bool high) onCapture;
  final VoidCallback onCalculate, onWrite;
  final ValueChanged<int> onMapChanged;

  @override
  State<StarThermalNucEditor> createState() => _NucEditorState();
}

class _NucEditorState extends State<StarThermalNucEditor> {
  int _step = 0;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (var i = 0; i < 3; i++)
            ChoiceChip(
              label: Text(['1  低温参考', '2  高温参考', '3  增益核验'][i]),
              avatar: Icon(
                (i == 0 && widget.low != null) ||
                        (i == 1 && widget.high != null) ||
                        (i == 2 && widget.gains != null)
                    ? Icons.check_circle_outline
                    : Icons.circle_outlined,
                size: 16,
              ),
              selected: _step == i,
              onSelected: (_) => setState(() => _step = i),
            ),
        ],
      ),
      const SizedBox(height: 12),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: _step < 2 ? _reference(context, _step == 1) : _review(context),
        ),
      ),
    ],
  );

  Widget _reference(BuildContext context, bool high) {
    final reference = high ? widget.high : widget.low;
    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          high ? '对准均匀高温目标' : '对准均匀低温目标',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        Text(
          high
              ? '保持积分和工作参数与低温采集一致。等待目标稳定后，采集 100 张开快门原始帧。'
              : '让均匀目标覆盖整个视场，等待温度稳定后，采集 100 张开快门原始帧。',
        ),
        const SizedBox(height: 16),
        if (reference != null) ...[
          Text('参考均值  ${reference.average.toStringAsFixed(1)} AD'),
          const SizedBox(height: 8),
          Text(
            '帧均值范围  ${reference.frameMeans.reduce(math.min).toStringAsFixed(1)}–${reference.frameMeans.reduce(math.max).toStringAsFixed(1)} AD',
          ),
          const SizedBox(height: 16),
        ],
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: widget.editable ? () => widget.onCapture(high) : null,
              icon: const Icon(Icons.camera_outlined),
              label: Text(reference == null ? '采集 100 帧' : '重新采集'),
            ),
            OutlinedButton(
              onPressed: reference == null
                  ? null
                  : () => setState(() => _step = high ? 2 : 1),
              child: Text(high ? '下一步：增益核验' : '下一步：高温参考'),
            ),
          ],
        ),
      ],
    );
    if (reference == null) return controls;
    return CalibrationColumns(
      sideFirstWhenStacked: true,
      side: controls,
      main: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CalibrationPreviewBox(
            height: widget.previewHeight,
            child: StarThermalCalibrationPreview(
              values: reference.mean.map((v) => v.toDouble()).toList(),
            ),
          ),
          const SizedBox(height: 12),
          const Text('预览为相对 AD 灰度；帧均值范围用于检查目标稳定性。'),
        ],
      ),
    );
  }

  Widget _review(BuildContext context) {
    final gains = widget.gains;
    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('核验两点参考与增益', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 12),
        Text('低温参考  ${widget.low?.average.toStringAsFixed(1) ?? "未采集"} AD'),
        const SizedBox(height: 8),
        Text('高温参考  ${widget.high?.average.toStringAsFixed(1) ?? "未采集"} AD'),
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          onPressed:
              widget.editable && widget.low != null && widget.high != null
              ? widget.onCalculate
              : null,
          icon: const Icon(Icons.calculate_outlined),
          label: const Text('计算增益预览'),
        ),
        if (gains != null) ...[
          const SizedBox(height: 16),
          DropdownButton<int>(
            isExpanded: true,
            value: widget.map,
            items: List.generate(
              widget.mapCount,
              (i) => DropdownMenuItem(value: i, child: Text('目标 K 图 $i')),
            ),
            onChanged: widget.editable ? (v) => widget.onMapChanged(v!) : null,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: widget.editable ? widget.onWrite : null,
            icon: const Icon(Icons.save_outlined),
            label: const Text('写入所选 K 图并校验', textAlign: TextAlign.center),
          ),
          const SizedBox(height: 12),
          const Text('仅更新所选图的有效区域，该图原有坏点标记也会被替换。写入前需确认，并保存备份。'),
        ],
      ],
    );
    if (gains == null) return controls;
    return CalibrationColumns(
      sideFirstWhenStacked: true,
      side: controls,
      main: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CalibrationPreviewBox(
            height: widget.previewHeight,
            child: StarThermalCalibrationPreview(
              values: gains.map((v) => v.toDouble()).toList(),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Q13 增益 ${gains.reduce(math.min)}–${gains.reduce(math.max)} · 8192 = 1 倍',
          ),
        ],
      ),
    );
  }
}

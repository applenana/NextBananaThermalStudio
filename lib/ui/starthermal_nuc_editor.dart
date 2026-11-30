import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../starthermal/calibration_service.dart';
import '../starthermal/nuc_preview.dart';
import 'starthermal_nuc_live_preview.dart';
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
    required this.selectedMaps,
    required this.mapCount,
    required this.fpaKnotsCentiC,
    required this.deviceFpaCentiC,
    required this.deviceFpaReadAt,
    required this.anomalyBodyTemperatureC,
    required this.onCapture,
    required this.onCalculate,
    required this.onMapsChanged,
    required this.onAnomalyBodyTemperatureChanged,
    required this.onWrite,
    required this.onRestoreHistory,
    required this.preview,
    required this.previewActive,
    required this.previewStopping,
    required this.onStartPreview,
    required this.onStopPreview,
  });
  final bool editable;
  final double previewHeight;
  final NucReference? low, high;
  final List<int>? gains;
  final Set<int> selectedMaps;
  final int mapCount;
  final List<int> fpaKnotsCentiC;
  final int? deviceFpaCentiC;
  final DateTime? deviceFpaReadAt;
  final String anomalyBodyTemperatureC;
  final Future<void> Function(bool high) onCapture;
  final VoidCallback onCalculate, onWrite;
  final ValueChanged<Set<int>> onMapsChanged;
  final ValueChanged<String> onAnomalyBodyTemperatureChanged;
  final VoidCallback onRestoreHistory;
  final ValueListenable<NucPreviewFrame?> preview;
  final bool previewActive, previewStopping;
  final VoidCallback onStartPreview, onStopPreview;

  @override
  State<StarThermalNucEditor> createState() => _NucEditorState();
}

class _NucEditorState extends State<StarThermalNucEditor> {
  int _step = 0;
  late final TextEditingController _anomalyTemperature = TextEditingController(
    text: widget.anomalyBodyTemperatureC,
  );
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
              onSelected: !widget.editable || widget.previewActive
                  ? null
                  : (_) => setState(() => _step = i),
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
        const Text('低温与高温表面最好材质相同、观测角度相同，保持距离和其他条件一致，控制变量：只有温度不同，温差约 10°C。'),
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
        Text('核验温度参考与增益', style: Theme.of(context).textTheme.titleLarge),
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
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: widget.editable ? widget.onRestoreHistory : null,
            icon: const Icon(Icons.history_rounded),
            label: const Text('历史备份与恢复'),
          ),
        ),
        if (gains != null) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  '选择要写入的 K 图',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              TextButton.icon(
                onPressed: widget.editable
                    ? () => widget.onMapsChanged({
                        for (var i = 0; i < widget.mapCount; i++) i,
                      })
                    : null,
                icon: const Icon(Icons.select_all_rounded),
                label: const Text('全选'),
              ),
              TextButton(
                onPressed: widget.editable
                    ? () => widget.onMapsChanged({})
                    : null,
                child: const Text('清空'),
              ),
            ],
          ),
          for (var i = 0; i < widget.mapCount; i++)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              value: widget.selectedMaps.contains(i),
              onChanged: widget.editable
                  ? (selected) {
                      final maps = Set<int>.of(widget.selectedMaps);
                      if (selected == true) {
                        maps.add(i);
                      } else {
                        maps.remove(i);
                      }
                      widget.onMapsChanged(maps);
                    }
                  : null,
              title: Text('K 图 $i'),
              subtitle: Text(
                'FPA 标称范围：${fpaMapRangeLabel(i, widget.fpaKnotsCentiC)}',
              ),
            ),
          const Text('温区按模组 JwTab 阈值划分；运行时切换带有约 0.5°C 滞回。'),
          const SizedBox(height: 12),
          ValueListenableBuilder<NucPreviewFrame?>(
            valueListenable: widget.preview,
            builder: (context, preview, _) {
              final liveFpa = preview?.fpa;
              final recordedFpa = widget.deviceFpaCentiC == null
                  ? null
                  : widget.deviceFpaCentiC! / 100.0;
              final fpa = liveFpa ?? recordedFpa;
              final selectedMap = fpa == null
                  ? null
                  : selectNucMap(fpa, widget.fpaKnotsCentiC, -1);
              return Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(
                    context,
                  ).colorScheme.secondaryContainer.withValues(alpha: .45),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      fpa == null
                          ? '尚未取得设备 FPA 温度'
                          : '设备 FPA ${fpa.toStringAsFixed(2)}°C'
                                '${liveFpa != null ? (widget.previewActive ? ' · 实时' : ' · 预览最后读取') : ' · 进入维护前读取'}',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    if (liveFpa == null && widget.deviceFpaReadAt != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        '读取时间：${_formatTime(widget.deviceFpaReadAt!)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                    const SizedBox(height: 6),
                    Text(
                      selectedMap == null
                          ? '请结合各 K 图显示的 FPA 标称范围选择。'
                          : '按当前 FPA，模组运行时对应 K 图 $selectedMap：'
                                '${fpaMapRangeLabel(selectedMap, widget.fpaKnotsCentiC)}。',
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '请结合当前设备 FPA、花纹异常时记录的机身外壳温度和异常工况，选择需要覆盖的 K 图温区。若记录过异常发生时的 FPA，优先勾选对应图及需要覆盖的相邻温区；机身外壳温度用于描述工况，不能直接换算为 FPA 温区。',
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _anomalyTemperature,
                      enabled: widget.editable,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                        signed: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(
                          RegExp(r'^-?\d*\.?\d*$'),
                        ),
                      ],
                      onChanged: (value) {
                        widget.onAnomalyBodyTemperatureChanged(value);
                        setState(() {});
                      },
                      decoration: const InputDecoration(
                        labelText: '花纹异常时的机身外壳温度（°C）',
                        hintText: '例如 38.5',
                        helperText: '可选记录；未测量时留空。写入记录会保存此温度。',
                        isDense: true,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: widget.editable && widget.selectedMaps.isNotEmpty
                ? widget.onWrite
                : null,
            icon: const Icon(Icons.save_outlined),
            label: Text(
              '写入所选 ${widget.selectedMaps.length} 张 K 图并校验',
              textAlign: TextAlign.center,
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            '仅更新已勾选 K 图的有效区域，图中原有坏点标记也会被替换。批量写入前会保存完整 K 区及每张所选图的独立备份；即使程序意外退出，也可从事务恢复目录取回原始数据。',
          ),
        ],
      ],
    );
    if (gains == null) return controls;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StarThermalNucLivePreview(
          preview: widget.preview,
          active: widget.previewActive,
          stopping: widget.previewStopping,
          editable: widget.editable,
          previewHeight: widget.previewHeight,
          onStart: widget.onStartPreview,
          onStop: widget.onStopPreview,
        ),
        const Divider(height: 32),
        CalibrationColumns(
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
        ),
      ],
    );
  }

  static String _formatTime(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  @override
  void didUpdateWidget(covariant StarThermalNucEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.anomalyBodyTemperatureC != widget.anomalyBodyTemperatureC &&
        _anomalyTemperature.text != widget.anomalyBodyTemperatureC) {
      _anomalyTemperature.value = TextEditingValue(
        text: widget.anomalyBodyTemperatureC,
        selection: TextSelection.collapsed(
          offset: widget.anomalyBodyTemperatureC.length,
        ),
      );
    }
  }

  @override
  void dispose() {
    _anomalyTemperature.dispose();
    super.dispose();
  }
}

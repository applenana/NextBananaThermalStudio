import 'package:flutter/material.dart';
import '../starthermal/calibration_math.dart';
import 'starthermal_calibration_preview.dart';
import 'starthermal_calibration_layout.dart';

/// Image-led inspection with a separate candidate panel; no USB work in the UI.
class StarThermalBadPixelEditor extends StatefulWidget {
  const StarThermalBadPixelEditor({
    super.key,
    required this.editable,
    required this.previewHeight,
    required this.detection,
    required this.selected,
    required this.existing,
    required this.mapCount,
    required this.markedMaps,
    required this.ignoreExisting,
    required this.responseCheck,
    required this.onIgnoreExisting,
    required this.onResponseCheck,
    required this.onDetect,
    required this.onSelection,
    required this.onWrite,
    required this.onClearExisting,
    required this.onRestoreHistory,
  });
  final bool editable, ignoreExisting, responseCheck;
  final double previewHeight;
  final BadPixelDetection? detection;
  final Set<int> selected, existing;
  final int mapCount;
  final int Function(int) markedMaps;
  final ValueChanged<bool> onIgnoreExisting, onResponseCheck;
  final ValueChanged<Set<int>> onSelection;
  final VoidCallback onDetect, onWrite, onClearExisting;
  final VoidCallback onRestoreHistory;

  @override
  State<StarThermalBadPixelEditor> createState() => _BadPixelEditorState();
}

class _BadPixelEditorState extends State<StarThermalBadPixelEditor> {
  final _coordinates = TextEditingController();
  final _candidateScroll = ScrollController();
  final _candidateKey = GlobalKey();
  String? _coordinateError;

  void _toggle(int index) {
    if (!widget.editable || widget.markedMaps(index) == widget.mapCount) return;
    final points = Set<int>.of(widget.selected);
    if (!points.add(index)) points.remove(index);
    widget.onSelection(points);
  }

  void _addCoordinates() {
    final parts = _coordinates.text
        .trim()
        .split(RegExp(r'[,，\s]+'))
        .map(int.tryParse)
        .toList();
    if (parts.length != 2 ||
        parts.any((v) => v == null) ||
        parts[0]! < 0 ||
        parts[0]! > 119 ||
        parts[1]! < 2 ||
        parts[1]! > 91) {
      setState(() => _coordinateError = 'X 为 0–119，Y 为 2–91');
      return;
    }
    final index = parts[1]! * 120 + parts[0]!;
    if (widget.markedMaps(index) == widget.mapCount) {
      setState(() => _coordinateError = '该位置已在全部 K 图中标记');
      return;
    }
    widget.onSelection({...widget.selected, index});
    setState(() => _coordinateError = null);
    _coordinates.clear();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '对准稳定、均匀目标，开始检测',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 6),
              const Text('采集 24 张关快门帧。启用响应检测时，另采集 24 张开快门帧；场景边缘可能形成候选，请逐一审核。'),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: widget.editable ? widget.onRestoreHistory : null,
                    icon: const Icon(Icons.history_rounded),
                    label: const Text('历史备份与恢复'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: widget.editable ? widget.onDetect : null,
                    icon: const Icon(Icons.center_focus_strong_rounded),
                    label: Text(widget.detection == null ? '采集并检测' : '重新检测'),
                  ),
                  FilterChip(
                    label: const Text('检测开快门响应'),
                    selected: widget.responseCheck,
                    onSelected: widget.editable ? widget.onResponseCheck : null,
                  ),
                  Text(
                    '已有标记 ${widget.existing.length} 个 · ${widget.mapCount} 张 K 图',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      CalibrationColumns(
        main: _image(context),
        side: KeyedSubtree(key: _candidateKey, child: _candidates(context)),
      ),
      const SizedBox(height: 12),
      Card(
        child: ExpansionTile(
          title: const Text('高级选项与已有标记'),
          children: [
            SwitchListTile(
              title: const Text('忽略已有坏点预修复'),
              subtitle: const Text('默认先修复已标记位置，避免影响邻域检测'),
              value: widget.ignoreExisting,
              onChanged: widget.editable ? widget.onIgnoreExisting : null,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text('清除全部已有坏点标记'),
                  const SizedBox(height: 6),
                  const Text('将更新所有 K 图，需要单独确认并回读校验'),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton(
                      onPressed: widget.editable && widget.existing.isNotEmpty
                          ? widget.onClearExisting
                          : null,
                      child: const Text('清除标记…'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _image(BuildContext context) {
    final detection = widget.detection;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('像素审核', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            if (detection == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.grid_on_rounded, size: 40),
                    SizedBox(height: 12),
                    Text('检测完成后在此审核图像', textAlign: TextAlign.center),
                  ],
                ),
              )
            else
              CalibrationPreviewBox(
                height: widget.previewHeight,
                child: StarThermalCalibrationPreview(
                  values: detection.preview,
                  points: widget.selected,
                  existing: widget.existing,
                  onToggle: widget.editable ? _toggle : null,
                ),
              ),
            const SizedBox(height: 12),
            const Text('红圈：待写入 · 青圈：已有标记\n点击图像可增删选择。使用模组原始坐标，X 0–119，Y 2–91。'),
            if (detection != null) ...[
              const SizedBox(height: 8),
              Text(
                '空间阈值 ${detection.threshold.toStringAsFixed(2)} AD · 持续率 ≥75%',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (detection.responseThreshold != null)
                Text(
                  '响应阈值 ${detection.responseThreshold!.toStringAsFixed(2)} AD',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _candidates(BuildContext context) {
    final points = {...?widget.detection?.points, ...widget.selected}.toList()
      ..sort();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '待写入 ${widget.selected.length} 个位置',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: widget.editable && widget.detection != null
                      ? () => widget.onSelection({
                          ...widget.selected,
                          ...widget.detection!.points.where(
                            (i) => widget.markedMaps(i) < widget.mapCount,
                          ),
                        })
                      : null,
                  child: const Text('选择全部候选'),
                ),
                TextButton(
                  onPressed: widget.editable && widget.selected.isNotEmpty
                      ? () => widget.onSelection({})
                      : null,
                  child: const Text('取消选择'),
                ),
              ],
            ),
            SizedBox(
              height: points.isEmpty
                  ? null
                  : widget.previewHeight.clamp(140.0, 300.0),
              child: points.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Text(
                        '尚无候选，可先检测\n或手动添加坐标',
                        textAlign: TextAlign.center,
                      ),
                    )
                  : Scrollbar(
                      controller: _candidateScroll,
                      child: ListView.builder(
                        controller: _candidateScroll,
                        primary: false,
                        itemCount: points.length,
                        itemBuilder: (_, i) {
                          final index = points[i],
                              marked = widget.markedMaps(index);
                          return CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text('(${index % 120}, ${index ~/ 120})'),
                            subtitle: Text(
                              '已标记 $marked/${widget.mapCount} 张 K 图',
                            ),
                            value: widget.selected.contains(index),
                            onChanged:
                                widget.editable && marked < widget.mapCount
                                ? (_) => _toggle(index)
                                : null,
                          );
                        },
                      ),
                    ),
            ),
            const Divider(),
            TextField(
              controller: _coordinates,
              enabled: widget.editable,
              decoration: InputDecoration(
                labelText: '手动添加坐标',
                hintText: '60,46',
                errorText: _coordinateError,
                suffixIcon: IconButton(
                  tooltip: '添加位置',
                  onPressed: widget.editable ? _addCoordinates : null,
                  icon: const Icon(Icons.add_rounded),
                ),
              ),
              onSubmitted: widget.editable ? (_) => _addCoordinates() : null,
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: widget.editable && widget.selected.isNotEmpty
                  ? widget.onWrite
                  : null,
              icon: const Icon(Icons.save_outlined),
              label: const Text('写入选择并校验'),
            ),
            const SizedBox(height: 8),
            const Text('仅写入所选位置；确认后保存备份，完成全部 K 区回读核验。'),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _candidateScroll.dispose();
    _coordinates.dispose();
    super.dispose();
  }
}

import 'dart:io' show Platform;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../logging/app_log_service.dart';
import '../main.dart'
    show
        appMaxDeviceBaud,
        appMaxDeviceBaudOptions,
        setMaxDeviceBaud,
        appBaudTolerance,
        setBaudTolerance;

class DeviceMaxBaudSettingsControl extends StatelessWidget {
  const DeviceMaxBaudSettingsControl({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: appMaxDeviceBaud,
      builder: (context, maxBaud, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InputDecorator(
            decoration: const InputDecoration(
              labelText: '设备最高波特率',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<int>(
                value: maxBaud,
                isExpanded: true,
                isDense: true,
                items: appMaxDeviceBaudOptions
                    .map(
                      (baud) =>
                          DropdownMenuItem(value: baud, child: Text('$baud')),
                    )
                    .toList(),
                onChanged: (baud) async {
                  if (baud == null) return;
                  try {
                    await setMaxDeviceBaud(baud);
                  } catch (error) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('设置设备最高波特率失败：$error')),
                      );
                    }
                  }
                },
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '仅限制星象设备的自动速率试探，并在下次连接时生效。手动连接速率仍由连接栏波特率选择器控制。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          ValueListenableBuilder<bool>(
            valueListenable: appBaudTolerance,
            builder: (context, enabled, _) => SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('波特率容忍模式'),
              subtitle: const Text(
                '允许根据设备应答片段尝试高速档，不要求连续完整应答。'
                '可能增加丢帧或连接失败；热像和照片仍保留完整校验。下次连接生效。',
              ),
              value: enabled,
              onChanged: (value) async {
                try {
                  await setBaudTolerance(value);
                } catch (error) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('设置波特率容忍模式失败：$error')),
                    );
                  }
                }
              },
            ),
          ),
        ],
      ),
    );
  }
}

class HostLogExportControl extends StatelessWidget {
  const HostLogExportControl({super.key});

  Future<void> _export(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final bytes = await AppLogService.instance.readAllBytes();
      final date = DateTime.now();
      String two(int value) => value.toString().padLeft(2, '0');
      final name =
          'BananaThermalStudio_${date.year}${two(date.month)}${two(date.day)}_${two(date.hour)}${two(date.minute)}${two(date.second)}.log';
      final path = await FilePicker.platform.saveFile(
        dialogTitle: '导出上位机总日志',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: const ['log'],
        bytes: bytes,
        lockParentWindow: Platform.isWindows,
      );
      if (path == null || path.isEmpty) {
        AppLog.info('host.logging.export', '用户取消导出总日志');
      } else {
        AppLog.info('host.logging.export', '总日志已导出：$path');
        if (context.mounted) {
          messenger.showSnackBar(const SnackBar(content: Text('日志已导出')));
        }
      }
    } catch (error, stackTrace) {
      AppLog.error('host.logging.export', error, stackTrace);
      if (context.mounted) {
        messenger.showSnackBar(SnackBar(content: Text('导出日志失败：$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: FilledButton.icon(
      onPressed: () => _export(context),
      icon: const Icon(Icons.file_download_outlined),
      label: const Text('导出上位机总日志'),
    ),
  );
}

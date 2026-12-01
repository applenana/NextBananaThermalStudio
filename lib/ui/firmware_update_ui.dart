import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../firmware/android_uf2_flasher.dart';
import '../firmware/firmware_update.dart';
import '../firmware/firmware_update_service.dart';
import '../serial/serial_service.dart';
import '../starthermal/baud_settings.dart';
import '../update/app_update.dart' show AppVersion;
import 'banana_toast.dart';

String? _presentingFirmwareTag;

bool get _automaticFirmwareFlashSupported =>
    Platform.isWindows || Platform.isAndroid;

bool get _customFirmwareFlashSupported =>
    Platform.isWindows ||
    Platform.isAndroid ||
    Platform.isMacOS ||
    Platform.isLinux;

Future<void> checkFirmwareForConnectedDevice(
  BuildContext context,
  AppState app,
) async {
  final identity = FirmwareDeviceIdentity.fromDeviceInfo(app.deviceInfo);
  if (!identity.canFlash) return;
  final notice = await FirmwareUpdateService.instance.checkForUpdate(identity);
  if (notice == null || !context.mounted) return;
  await showFirmwareUpdateAvailableDialog(context, app, notice);
}

Future<void> showFirmwareUpdateAvailableDialog(
  BuildContext context,
  AppState app,
  FirmwareUpdateNotice notice,
) async {
  if (_presentingFirmwareTag == notice.latest.tagName) return;
  _presentingFirmwareTag = notice.latest.tagName;
  try {
    final manage = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.memory_rounded),
        title: Text(
          notice.identity.requiresProductMigration
              ? '可迁移到统一固件 ${notice.latest.tagName}'
              : '发现设备固件 ${notice.latest.tagName}',
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _VersionCard(
                current: notice.identity.currentVersion ?? '未知',
                target: notice.latest.tagName,
              ),
              const SizedBox(height: 12),
              Text(
                '设备：${notice.identity.productName} · ${notice.identity.model}\n'
                '版本来源：${notice.catalog.sourceLabel}',
              ),
              if (notice.catalog.singleSourceFallback) ...[
                const SizedBox(height: 10),
                const _WarningBox(
                  text:
                      '官方 GitHub 当前不可用，版本列表仅来自一个镜像。'
                      '烧录前仍会验证 GitHub 摘要、manifest、文件大小和 UF2 SHA-256。',
                ),
              ],
              const SizedBox(height: 10),
              Text(
                notice.identity.requiresProductMigration
                    ? '这是从旧 v2.2 产品线迁移到统一固件，属于产品线迁移，不是普通版本更新。首次仅提供与原设备容量匹配的 standard 版本。'
                    : _automaticFirmwareFlashSupported
                    ? '你可以立即自动烧录，也可以在固件管理中选择任意正式版本进行升级、降级或重刷。'
                    : '你可以查看并选择任意正式版本；自动烧录目前支持 Windows 和 Android。',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('稍后'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.tune_rounded),
            label: Text(
              _automaticFirmwareFlashSupported ? '选择版本并烧录' : '查看固件版本',
            ),
          ),
        ],
      ),
    );
    if (manage == true && context.mounted) {
      await showFirmwareManagerDialog(
        context,
        app,
        initialRelease: notice.latest,
        initialCatalog: notice.catalog,
      );
    }
  } finally {
    if (_presentingFirmwareTag == notice.latest.tagName) {
      _presentingFirmwareTag = null;
    }
  }
}

Future<void> showFirmwareManagerDialog(
  BuildContext context,
  AppState app, {
  FirmwareDeviceIdentity? identityOverride,
  FirmwareRelease? initialRelease,
  FirmwareCatalog? initialCatalog,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _FirmwareManagerDialog(
      app: app,
      identity:
          identityOverride ??
          FirmwareDeviceIdentity.fromDeviceInfo(app.deviceInfo),
      initialRelease: initialRelease,
      initialCatalog: initialCatalog,
    ),
  );
}

Future<void> showCustomFirmwareFlashDialog(BuildContext context, AppState app) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _CustomFirmwareFlashDialog(app: app),
  );
}

class FirmwareUpdateSettingsControl extends StatefulWidget {
  const FirmwareUpdateSettingsControl({super.key});

  @override
  State<FirmwareUpdateSettingsControl> createState() =>
      _FirmwareUpdateSettingsControlState();
}

class _FirmwareUpdateSettingsControlState
    extends State<FirmwareUpdateSettingsControl> {
  final _service = FirmwareUpdateService.instance;
  Timer? _usbProbeTimer;
  AndroidFirmwareUsbState? _androidUsbState;
  Object? _androidUsbError;
  bool _usbProbeInFlight = false;

  @override
  void initState() {
    super.initState();
    _service.snapshot.addListener(_refresh);
    _service.automaticCheckEnabled.addListener(_refresh);
    _service.recoverySession.addListener(_refresh);
    unawaited(_service.initialize().then((_) => _refresh()));
    if (Platform.isAndroid) {
      unawaited(_probeAndroidUsb());
      _usbProbeTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_probeAndroidUsb()),
      );
    }
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _probeAndroidUsb() async {
    if (!Platform.isAndroid || _usbProbeInFlight) return;
    _usbProbeInFlight = true;
    try {
      final state = await AndroidUf2Flasher.inspectUsbState();
      if (mounted) {
        setState(() {
          _androidUsbState = state;
          _androidUsbError = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _androidUsbError = error);
    } finally {
      _usbProbeInFlight = false;
    }
  }

  @override
  void dispose() {
    _usbProbeTimer?.cancel();
    _service.snapshot.removeListener(_refresh);
    _service.automaticCheckEnabled.removeListener(_refresh);
    _service.recoverySession.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _check(AppState app) async {
    final identity = FirmwareDeviceIdentity.fromDeviceInfo(app.deviceInfo);
    final notice = await _service.checkForUpdate(identity, manual: true);
    if (!mounted) return;
    if (notice != null) {
      await showFirmwareUpdateAvailableDialog(context, app, notice);
      return;
    }
    BananaToast.show(
      context,
      _service.snapshot.value.message ?? '未发现可用固件更新',
      icon: _service.snapshot.value.phase == FirmwareUpdatePhase.error
          ? Icons.error_outline_rounded
          : Icons.verified_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<AppState>(
      builder: (context, app, _) {
        final connected = app.status == ConnectionStatus.connected;
        final liveIdentity = FirmwareDeviceIdentity.fromDeviceInfo(
          app.deviceInfo,
        );
        final recovery = _service.recoverySession.value;
        final bootloaders = _androidUsbState?.bootloaders ?? const [];
        final canRecover =
            Platform.isAndroid &&
            !connected &&
            bootloaders.length == 1 &&
            recovery != null;
        final identity = liveIdentity.canFlash
            ? liveIdentity
            : canRecover
            ? recovery.identity
            : liveIdentity;
        final checking =
            _service.snapshot.value.phase == FirmwareUpdatePhase.checking;
        final variant = identity.canFlash
            ? _service.variantFor(identity)
            : null;
        final scheme = Theme.of(context).colorScheme;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  identity.canFlash
                      ? Icons.verified_user_rounded
                      : connected
                      ? Icons.gpp_bad_rounded
                      : Icons.usb_off_rounded,
                  color: identity.canFlash
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        canRecover
                            ? '已检测到 RP2040 USB 磁盘 · 可恢复烧录'
                            : identity.canFlash
                            ? '${identity.productName} · ${identity.currentVersion ?? '版本未知'}'
                            : connected
                            ? '当前设备不允许使用此固件源'
                            : '连接设备后识别型号与固件版本',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        canRecover
                            ? '上次已确认 ${identity.model} · '
                                  '目标 ${recovery.targetTag} · ${recovery.variant.label}'
                            : identity.canFlash
                            ? '${identity.reason} · '
                                  '${variant?.label ?? '尚未确认 Flash 变体'}'
                            : _androidUsbError != null
                            ? 'USB 状态读取失败：$_androidUsbError'
                            : bootloaders.length > 1
                            ? '检测到多个 RP2040 USB 磁盘，请只保留待烧录设备'
                            : identity.reason,
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: identity.canFlash && !checking
                      ? () => _check(app)
                      : null,
                  icon: checking
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(checking ? '检查中' : '检查新版本'),
                ),
                OutlinedButton.icon(
                  onPressed: identity.canFlash && (connected || canRecover)
                      ? () => showFirmwareManagerDialog(
                          context,
                          app,
                          identityOverride: identity,
                        )
                      : null,
                  icon: const Icon(Icons.developer_board_rounded, size: 18),
                  label: const Text('固件管理 / 升降级'),
                ),
                OutlinedButton.icon(
                  onPressed:
                      _customFirmwareFlashSupported &&
                          !_service.snapshot.value.busy
                      ? () => showStarThermalRescueOtaDialog(context, app)
                      : null,
                  icon: const Icon(Icons.emergency_rounded, size: 18),
                  label: const Text('星像救援 OTA'),
                ),
                OutlinedButton.icon(
                  onPressed:
                      _customFirmwareFlashSupported &&
                          !_service.snapshot.value.busy
                      ? () => showCustomFirmwareFlashDialog(context, app)
                      : null,
                  icon: const Icon(Icons.upload_file_rounded, size: 18),
                  label: const Text('烧录自定义 UF2'),
                ),
                TextButton.icon(
                  onPressed: () async {
                    try {
                      await _service.openReleasePage();
                    } catch (error) {
                      if (context.mounted) {
                        BananaToast.show(context, error.toString());
                      }
                    }
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: const Text('Releases'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('连接后自动检查固件更新'),
              subtitle: const Text('按双光、普通热成像或星像的设备身份查询对应固件；未知型号不会匹配或烧录'),
              value: _service.automaticCheckEnabled.value,
              onChanged: _service.setAutomaticCheckEnabled,
            ),
          ],
        );
      },
    );
  }
}

Future<void> showStarThermalRescueOtaDialog(
  BuildContext context,
  AppState app,
) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _StarThermalRescueOtaDialog(app: app),
  );
}

class _StarThermalRescueOtaDialog extends StatefulWidget {
  const _StarThermalRescueOtaDialog({required this.app});

  final AppState app;

  @override
  State<_StarThermalRescueOtaDialog> createState() =>
      _StarThermalRescueOtaDialogState();
}

class _StarThermalRescueOtaDialogState
    extends State<_StarThermalRescueOtaDialog> {
  final _service = FirmwareUpdateService.instance;
  FirmwareCatalog? _catalog;
  List<SerialPortInfo> _ports = const [];
  FirmwareRelease? _selectedRelease;
  String? _selectedPort;
  Object? _catalogError;
  Object? _portError;
  bool _loadingCatalog = true;
  bool _loadingPorts = false;
  bool _running = false;
  bool _attempted = false;
  bool _completed = false;
  int _baud = 115200;

  List<FirmwareRelease> get _releases =>
      _catalog?.releases.where((release) => release.isStarThermal).toList() ??
      const <FirmwareRelease>[];

  @override
  void initState() {
    super.initState();
    _service.snapshot.addListener(_refresh);
    unawaited(_loadCatalog());
    unawaited(_refreshPorts());
  }

  @override
  void dispose() {
    _service.snapshot.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _loadCatalog() async {
    setState(() {
      _loadingCatalog = true;
      _catalogError = null;
    });
    try {
      final catalog = await _service.loadCatalog(force: true);
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        final releases = _releases;
        _selectedRelease = releases.isEmpty ? null : releases.first;
      });
    } catch (error) {
      if (mounted) setState(() => _catalogError = error);
    } finally {
      if (mounted) setState(() => _loadingCatalog = false);
    }
  }

  Future<void> _refreshPorts() async {
    setState(() {
      _loadingPorts = true;
      _portError = null;
    });
    try {
      final ports = await SerialService.listPortsAsync();
      if (!mounted) return;
      setState(() {
        _ports = ports;
        if (!_ports.any((port) => port.name == _selectedPort)) {
          _selectedPort = ports.length == 1 ? ports.single.name : null;
        }
      });
    } catch (error) {
      if (mounted) setState(() => _portError = error);
    } finally {
      if (mounted) setState(() => _loadingPorts = false);
    }
  }

  Future<void> _start() async {
    final release = _selectedRelease;
    final port = _selectedPort;
    if (_running || release == null || port == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.emergency_rounded),
        title: const Text('确认星像救援 OTA'),
        content: Text(
          '仅对星像 StarThermal 使用此流程。先按住 B1+B2 给设备上电，'
          '看到 OTA 页面后松开；确认目标串口为 $port。\n\n'
          '将安装已验证签名的 ${release.tagName}，重启后自动回连核对版本。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.memory_rounded),
            label: const Text('开始等待设备'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _running = true;
      _attempted = true;
      _completed = false;
    });
    try {
      await _service.flashStarThermalRescue(
        app: widget.app,
        port: port,
        baud: _baud,
        release: release,
      );
      _completed = true;
      if (mounted) {
        BananaToast.show(
          context,
          '星像救援 OTA 完成，已核对 ${release.tagName}',
          icon: Icons.verified_rounded,
        );
      }
    } catch (_) {
      // The shared update snapshot contains the actionable error text.
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final update = _service.snapshot.value;
    final busy = _running || update.busy;
    final completed =
        _completed && update.phase == FirmwareUpdatePhase.completed;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: const Icon(Icons.emergency_rounded),
      title: const Text('星像串口救援 OTA'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '适用于按住 B1+B2 开机进入 OTA 页面、尚未启动热像与 GetSysInfo 的设备。'
                '只使用带官方签名的星像串口 OTA 固件。',
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _selectedPort,
                      decoration: const InputDecoration(
                        labelText: '救援串口',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final port in _ports)
                          DropdownMenuItem(
                            value: port.name,
                            child: Text(
                              '${port.name} · ${port.description.isEmpty ? '串口设备' : port.description}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: busy
                          ? null
                          : (value) => setState(() => _selectedPort = value),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '刷新串口',
                    onPressed: busy || _loadingPorts ? null : _refreshPorts,
                    icon: _loadingPorts
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh_rounded),
                  ),
                ],
              ),
              if (_portError != null) ...[
                const SizedBox(height: 8),
                _WarningBox(text: '读取串口失败：$_portError'),
              ] else if (_ports.isEmpty && !_loadingPorts) ...[
                const SizedBox(height: 8),
                const _WarningBox(text: '未发现串口设备；连接救援 USB 后刷新列表。'),
              ],
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: _baud,
                decoration: const InputDecoration(
                  labelText: '设备当前波特率',
                  border: OutlineInputBorder(),
                ),
                items: starThermalSupportedBauds
                    .map(
                      (baud) => DropdownMenuItem(
                        value: baud,
                        child: Text('$baud bps'),
                      ),
                    )
                    .toList(),
                onChanged: busy
                    ? null
                    : (value) => setState(() => _baud = value ?? 115200),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _selectedRelease?.tagName,
                decoration: const InputDecoration(
                  labelText: '星像正式固件',
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final release in _releases)
                    DropdownMenuItem(
                      value: release.tagName,
                      child: Text(release.tagName),
                    ),
                ],
                onChanged: busy
                    ? null
                    : (tag) => setState(() {
                        _selectedRelease = _releases
                            .cast<FirmwareRelease?>()
                            .firstWhere(
                              (release) => release?.tagName == tag,
                              orElse: () => null,
                            );
                      }),
              ),
              if (_loadingCatalog) ...[
                const SizedBox(height: 10),
                const LinearProgressIndicator(),
                const SizedBox(height: 6),
                const Text('正在读取星像正式版本…'),
              ],
              if (_catalogError != null) ...[
                const SizedBox(height: 8),
                _WarningBox(text: '读取固件版本失败：$_catalogError'),
              ] else if (!_loadingCatalog && _releases.isEmpty) ...[
                const SizedBox(height: 8),
                const _WarningBox(text: '当前版本列表中没有星像正式固件。'),
              ],
              if (busy) ...[
                const SizedBox(height: 14),
                if (update.progress != null)
                  LinearProgressIndicator(value: update.progress)
                else
                  const LinearProgressIndicator(),
                const SizedBox(height: 8),
                Text(update.message ?? '正在处理救援 OTA…'),
              ] else if (_attempted &&
                  update.phase == FirmwareUpdatePhase.error &&
                  update.message != null) ...[
                const SizedBox(height: 10),
                _WarningBox(text: update.message!),
              ] else if (completed && update.message != null) ...[
                const SizedBox(height: 10),
                Text(update.message!, style: TextStyle(color: scheme.primary)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: Text(completed ? '完成' : '关闭'),
        ),
        FilledButton.icon(
          onPressed:
              busy ||
                  completed ||
                  _loadingCatalog ||
                  _selectedPort == null ||
                  _selectedRelease == null
              ? null
              : _start,
          icon: const Icon(Icons.upload_rounded),
          label: Text(
            _running
                ? '等待/升级中'
                : _attempted && update.phase == FirmwareUpdatePhase.error
                ? '重试'
                : '开始救援 OTA',
          ),
        ),
      ],
    );
  }
}

class _CustomFirmwareFlashDialog extends StatefulWidget {
  const _CustomFirmwareFlashDialog({required this.app});

  final AppState app;

  @override
  State<_CustomFirmwareFlashDialog> createState() =>
      _CustomFirmwareFlashDialogState();
}

class _CustomFirmwareFlashDialogState
    extends State<_CustomFirmwareFlashDialog> {
  final _service = FirmwareUpdateService.instance;
  Timer? _probeTimer;
  CustomFirmwareImage? _image;
  AndroidFirmwareUsbState? _androidUsbState;
  List<Uf2Volume> _desktopVolumes = const [];
  Uf2Volume? _selectedDesktopVolume;
  Object? _fileError;
  Object? _deviceError;
  bool _selecting = false;
  bool _selectingTarget = false;
  bool _running = false;
  bool _probing = false;
  bool _requestingPermission = false;
  bool _riskConfirmed = false;

  @override
  void initState() {
    super.initState();
    _service.markReady('请选择自定义 UF2，并完成风险确认');
    _service.snapshot.addListener(_refresh);
    unawaited(_probeDevices());
    _probeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_probeDevices()),
    );
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _probeTimer?.cancel();
    _service.snapshot.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _probeDevices() async {
    if (_probing || _running) return;
    _probing = true;
    try {
      if (Platform.isAndroid) {
        final state = await AndroidUf2Flasher.inspectUsbState();
        if (mounted) {
          setState(() {
            _androidUsbState = state;
            _deviceError = null;
          });
        }
      } else {
        final volumes = await Uf2Flasher.findRp2040Volumes();
        if (mounted) {
          setState(() {
            _desktopVolumes = volumes;
            _deviceError = null;
          });
        }
      }
    } catch (error) {
      if (mounted) setState(() => _deviceError = error);
    } finally {
      if (mounted) {
        setState(() => _probing = false);
      } else {
        _probing = false;
      }
    }
  }

  Future<void> _selectFile() async {
    if (_selecting || _running) return;
    setState(() {
      _selecting = true;
      _fileError = null;
    });
    try {
      // Android 的 MIME 数据库通常不认识 .uf2。file_picker 若使用 custom
      // 过滤会在拉起系统选择器之前直接报 invalid_format_type，因此 Android
      // 选择任意文件，再由 prepareCustomFirmware 严格检查扩展名和 UF2 内容。
      final picked = await FilePicker.platform.pickFiles(
        type: Platform.isAndroid ? FileType.any : FileType.custom,
        allowedExtensions: Platform.isAndroid ? null : const ['uf2'],
        allowMultiple: false,
      );
      if (picked == null) return;
      final path = picked.files.single.path;
      if (path == null || path.isEmpty) {
        throw StateError('文件选择器没有返回可读取的本地路径');
      }
      if (mounted) {
        setState(() {
          _image = null;
          _riskConfirmed = false;
        });
      }
      final image = await _service.prepareCustomFirmware(File(path));
      if (mounted) setState(() => _image = image);
    } catch (error) {
      if (mounted) setState(() => _fileError = error);
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  Future<void> _requestPermission() async {
    final device = _androidUsbState?.singleBootloader;
    if (device == null || _requestingPermission || _running) return;
    setState(() {
      _requestingPermission = true;
      _deviceError = null;
    });
    try {
      await AndroidUf2Flasher.requestPermission(device);
      await _probeDevices();
    } catch (error) {
      if (mounted) setState(() => _deviceError = error);
    } finally {
      if (mounted) setState(() => _requestingPermission = false);
    }
  }

  Future<Uf2Volume?> _selectDesktopTarget() async {
    if (!Platform.isMacOS || _selectingTarget) return null;
    setState(() {
      _selectingTarget = true;
      _deviceError = null;
    });
    try {
      final path = await FilePicker.platform.getDirectoryPath(
        dialogTitle: '选择 RPI-RP2 磁盘根目录',
      );
      if (path == null || path.isEmpty) return null;
      final volume = await Uf2Flasher.inspectRp2040Volume(Directory(path));
      if (volume == null) {
        throw StateError('所选目录没有有效的 RP2040 INFO_UF2.TXT，请选择 RPI-RP2 磁盘根目录');
      }
      if (mounted) {
        setState(() {
          _selectedDesktopVolume = volume;
          _deviceError = null;
        });
      }
      return volume;
    } catch (error) {
      if (mounted) setState(() => _deviceError = error);
      return null;
    } finally {
      if (mounted) setState(() => _selectingTarget = false);
    }
  }

  Future<void> _startFlash() async {
    final image = _image;
    if (image == null || !_riskAccepted || !_targetReady) return;
    setState(() => _running = true);
    try {
      await _service.flashCustomFirmware(
        app: widget.app,
        image: image,
        selectedDesktopVolume: Platform.isMacOS ? _selectedDesktopVolume : null,
        selectDesktopVolume: Platform.isMacOS ? _selectDesktopTarget : null,
      );
      if (mounted) {
        setState(() => _riskConfirmed = false);
        BananaToast.show(
          context,
          _service.snapshot.value.message ?? '自定义 UF2 已提交',
          icon: Icons.warning_amber_rounded,
        );
      }
    } catch (error) {
      if (mounted) {
        BananaToast.show(
          context,
          _service.snapshot.value.message ?? error.toString(),
          icon: Icons.error_outline_rounded,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _running = false);
        unawaited(_probeDevices());
      }
    }
  }

  bool get _serialConnected =>
      widget.app.status == ConnectionStatus.connected &&
      widget.app.currentPort != null;

  List<Uf2Volume> get _desktopCandidates {
    final byPath = <String, Uf2Volume>{
      for (final volume in _desktopVolumes) volume.root.path: volume,
    };
    final selected = _selectedDesktopVolume;
    if (selected != null) byPath[selected.root.path] = selected;
    return byPath.values.toList();
  }

  bool get _targetReady {
    if (Platform.isAndroid) {
      final state = _androidUsbState;
      if (state == null || !state.usbHostSupported) return false;
      if (state.bootloaders.length > 1) return false;
      final bootloader = state.singleBootloader;
      if (_serialConnected && bootloader != null) return false;
      return _serialConnected || bootloader?.hasPermission == true;
    }
    final candidates = _desktopCandidates;
    if (candidates.length > 1) return false;
    if (_serialConnected && candidates.length == 1) return false;
    return _serialConnected || candidates.length == 1;
  }

  bool get _riskAccepted => _riskConfirmed;

  Widget _desktopDeviceCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final volumes = _desktopCandidates;
    late final IconData icon;
    late final String title;
    late final String detail;
    var isError = false;
    if (_deviceError != null) {
      icon = Icons.error_outline_rounded;
      title = '设备检测失败';
      detail = _deviceError.toString();
      isError = true;
    } else if (volumes.length > 1) {
      icon = Icons.warning_amber_rounded;
      title = '检测到多个 RP2040 UF2 磁盘';
      detail = '请只保留当前准备烧录的一台设备。';
      isError = true;
    } else if (_serialConnected && volumes.length == 1) {
      icon = Icons.warning_amber_rounded;
      title = '同时检测到串口设备和 UF2 磁盘';
      detail = '无法安全确定目标，请断开无关设备。';
      isError = true;
    } else if (volumes.length == 1) {
      icon = Icons.usb_rounded;
      title = 'RP2040 UF2 磁盘已就绪';
      detail = volumes.single.root.path;
    } else if (_serialConnected) {
      icon = Icons.settings_input_component_rounded;
      title = '串口设备已连接';
      detail = '开始后会尝试自动切换到 BOOTSEL；不支持时请按提示手动操作。';
    } else {
      icon = Icons.usb_off_rounded;
      title = '未检测到可烧录设备';
      detail = Platform.isMacOS
          ? '请让 RP2040 进入 RPI-RP2 模式，再通过下方按钮明确选择磁盘。'
          : '请连接串口设备，或让 RP2040 进入 RPI-RP2 / UF2 磁盘模式。';
    }
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isError ? scheme.errorContainer : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 3),
                Text(
                  detail,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                if (Platform.isMacOS) ...[
                  const SizedBox(height: 6),
                  TextButton.icon(
                    onPressed: _selectingTarget || _running
                        ? null
                        : _selectDesktopTarget,
                    icon: _selectingTarget
                        ? const SizedBox.square(
                            dimension: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.drive_file_move_rounded, size: 17),
                    label: const Text('选择 RPI-RP2 磁盘'),
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            onPressed: _probing || _running ? null : _probeDevices,
            tooltip: '重新检测',
            icon: _probing
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _service.snapshot.value;
    final busy = _running || state.busy;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: scheme.error),
      title: const Text('烧录自定义 UF2'),
      content: SizedBox(
        width: 700,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _WarningBox(
                text:
                    '高风险操作：自定义 UF2 未经过 BananaThermal 官方来源、型号、Flash 容量、'
                    '分区布局或功能兼容性验证。错误固件可能导致设备无法启动、串口消失、参数或照片丢失。',
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: busy || _selecting ? null : _selectFile,
                icon: _selecting
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.folder_open_rounded),
                label: Text(_image == null ? '选择 UF2 文件' : '重新选择 UF2 文件'),
              ),
              if (_fileError != null) ...[
                const SizedBox(height: 8),
                _WarningBox(text: '文件校验失败：$_fileError'),
              ],
              if (_image case final image?) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        image.originalName,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${(image.bytes / 1024 / 1024).toStringAsFixed(2)} MiB · '
                        '${image.blockCount} 个 UF2 块 · RP2040 基础结构校验通过',
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        'SHA-256  ${image.sha256}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '结构校验通过只说明文件是连续的 RP2040 主 Flash UF2，不代表它适用于当前热成像设备。',
                        style: TextStyle(color: scheme.error, fontSize: 11),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (Platform.isAndroid)
                _AndroidFirmwareConnectionCard(
                  serialConnected: _serialConnected,
                  usbState: _androidUsbState,
                  error: _deviceError,
                  probing: _probing,
                  requestingPermission: _requestingPermission,
                  busy: busy,
                  onRefresh: _probeDevices,
                  onRequestPermission: _requestPermission,
                  identityWarning:
                      'BOOTSEL 只能确认 RP2040 芯片，不能确认热成像型号；兼容性完全由用户自行负责。',
                )
              else
                _desktopDeviceCard(context),
              const SizedBox(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _riskConfirmed,
                onChanged: busy
                    ? null
                    : (value) => setState(() => _riskConfirmed = value == true),
                title: const Text('我已阅读上述风险，确认固件兼容性由我负责，并已备份重要数据'),
                subtitle: const Text('错误固件可能导致设备无法启动、串口消失或设备数据丢失'),
                controlAffinity: ListTileControlAffinity.leading,
              ),
              if (state.busy ||
                  state.phase == FirmwareUpdatePhase.completed ||
                  state.phase == FirmwareUpdatePhase.error) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: state.phase == FirmwareUpdatePhase.error
                        ? scheme.errorContainer
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(state.message ?? '正在处理自定义固件…'),
                      if (state.progress != null || state.busy) ...[
                        const SizedBox(height: 8),
                        LinearProgressIndicator(value: state.progress),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton.icon(
          onPressed: !busy && _image != null && _riskAccepted && _targetReady
              ? _startFlash
              : null,
          style: FilledButton.styleFrom(
            backgroundColor: scheme.error,
            foregroundColor: scheme.onError,
          ),
          icon: const Icon(Icons.warning_amber_rounded),
          label: const Text('承担风险并烧录'),
        ),
      ],
    );
  }
}

class _FirmwareManagerDialog extends StatefulWidget {
  const _FirmwareManagerDialog({
    required this.app,
    required this.identity,
    this.initialRelease,
    this.initialCatalog,
  });

  final AppState app;
  final FirmwareDeviceIdentity identity;
  final FirmwareRelease? initialRelease;
  final FirmwareCatalog? initialCatalog;

  @override
  State<_FirmwareManagerDialog> createState() => _FirmwareManagerDialogState();
}

class _FirmwareManagerDialogState extends State<_FirmwareManagerDialog> {
  final _service = FirmwareUpdateService.instance;
  FirmwareCatalog? _catalog;
  Object? _loadError;
  FirmwareRelease? _selectedRelease;
  FirmwareVariant? _selectedVariant;
  bool _loading = false;
  bool _running = false;
  bool _usbProbeInFlight = false;
  bool _requestingUsbPermission = false;
  AndroidFirmwareUsbState? _androidUsbState;
  Object? _androidUsbError;
  Timer? _usbProbeTimer;

  @override
  void initState() {
    super.initState();
    _catalog = widget.initialCatalog;
    _selectedRelease = widget.initialRelease;
    final recovery = _service.recoverySession.value;
    final matchingRecovery =
        recovery?.identity.deviceKey == widget.identity.deviceKey
        ? recovery
        : null;
    _selectedVariant =
        matchingRecovery?.variant ?? _service.variantFor(widget.identity);
    _service.snapshot.addListener(_refresh);
    if ((Platform.isAndroid && !widget.identity.isStarThermal)) {
      unawaited(_probeAndroidUsb());
      _usbProbeTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_probeAndroidUsb()),
      );
    }
    if (_catalog == null) {
      unawaited(_load());
    } else {
      _selectDefaultRelease(_catalog!);
    }
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  void _selectDefaultRelease(FirmwareCatalog catalog) {
    final compatible = _compatibleReleases(catalog.releases);
    if (_selectedRelease != null && compatible.contains(_selectedRelease)) {
      return;
    }
    _selectedRelease = null;
    if (compatible.isEmpty) return;
    final recovery = _service.recoverySession.value;
    if (recovery != null &&
        recovery.identity.deviceKey == widget.identity.deviceKey) {
      for (final release in compatible) {
        if (release.tagName == recovery.targetTag) {
          _selectedRelease = release;
          return;
        }
      }
    }
    _selectedRelease = compatible.first;
  }

  Future<void> _probeAndroidUsb() async {
    if (!(Platform.isAndroid && !widget.identity.isStarThermal) ||
        _usbProbeInFlight) {
      return;
    }
    _usbProbeInFlight = true;
    try {
      final state = await AndroidUf2Flasher.inspectUsbState();
      if (mounted) {
        setState(() {
          _androidUsbState = state;
          _androidUsbError = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _androidUsbError = error);
    } finally {
      _usbProbeInFlight = false;
    }
  }

  Future<void> _requestBootloaderPermission() async {
    final device = _androidUsbState?.singleBootloader;
    if (device == null || _requestingUsbPermission) return;
    setState(() {
      _requestingUsbPermission = true;
      _androidUsbError = null;
    });
    try {
      await AndroidUf2Flasher.requestPermission(device);
      await _probeAndroidUsb();
      if (mounted) {
        _service.markReady('RP2040 USB 磁盘已授权，可以继续烧录');
        BananaToast.show(
          context,
          'RP2040 USB 磁盘授权成功，可以继续烧录',
          icon: Icons.usb_rounded,
        );
      }
    } catch (error) {
      if (mounted) setState(() => _androidUsbError = error);
    } finally {
      if (mounted) setState(() => _requestingUsbPermission = false);
    }
  }

  @override
  void dispose() {
    _usbProbeTimer?.cancel();
    _service.snapshot.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _load({bool force = true}) async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final catalog = await _service.loadCatalog(force: force);
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        _selectDefaultRelease(catalog);
      });
    } catch (error) {
      if (mounted) setState(() => _loadError = error);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<FirmwareVariant> get _availableVariants {
    final profile = widget.identity.hardwareProfile;
    if (profile == null) return const [];
    final profileVariants = FirmwareVariant.values
        .where((variant) => variant.profile == profile)
        .toList();
    // 迁移设备按原屏幕尺寸预选推荐变体，但不限制用户选择其它
    // standard 变体；容量变化的风险在确认对话框中明确提示。
    return profileVariants;
  }

  List<FirmwareRelease> _compatibleReleases(List<FirmwareRelease> releases) {
    releases = releases
        .where((r) => r.isStarThermal == widget.identity.isStarThermal)
        .toList();
    if (widget.identity.isStarThermal) return releases;
    if (widget.identity.hardwareProfile == FirmwareHardwareProfile.dual &&
        !widget.identity.requiresProductMigration) {
      return releases;
    }
    return releases
        .where(
          (release) =>
              release.version.compareTo(AppVersion.tryParse('v1.8.0')!) >= 0,
        )
        .toList();
  }

  Future<void> _startFlash() async {
    final release = _selectedRelease;
    final variant = _selectedVariant;
    if (release == null || variant == null) return;
    if ((Platform.isAndroid && !widget.identity.isStarThermal)) {
      await _probeAndroidUsb();
      final usbState = _androidUsbState;
      final serialConnected =
          widget.app.status == ConnectionStatus.connected &&
          widget.app.currentPort != null;
      if (usbState == null || !usbState.usbHostSupported) {
        setState(
          () => _androidUsbError = StateError('此设备无法读取 Android USB Host 状态'),
        );
        return;
      }
      if (usbState.bootloaders.length > 1 ||
          (serialConnected && usbState.singleBootloader != null)) {
        setState(
          () => _androidUsbError = StateError(
            '无法唯一确认烧录目标，请只连接一台串口设备或一个 RP2040 USB 磁盘',
          ),
        );
        return;
      }
      if (!serialConnected && usbState.singleBootloader == null) {
        setState(
          () => _androidUsbError = StateError('未检测到串口设备或 RP2040 USB 磁盘'),
        );
        return;
      }
    }
    final confirmed = await _confirmFlash(release, variant);
    if (confirmed != true || !mounted) return;
    setState(() => _running = true);
    try {
      await _service.flashFirmware(
        app: widget.app,
        identity: widget.identity,
        release: release,
        variant: variant,
      );
      if (mounted) {
        BananaToast.show(
          context,
          '固件 ${release.tagName} 烧录并验证完成',
          icon: Icons.verified_rounded,
        );
      }
    } catch (error) {
      if (mounted) {
        BananaToast.show(
          context,
          _service.snapshot.value.message ?? error.toString(),
          icon: Icons.error_outline_rounded,
        );
      }
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<bool?> _confirmFlash(
    FirmwareRelease release,
    FirmwareVariant variant,
  ) {
    var backedUp = false;
    final current = AppVersion.tryParse(widget.identity.currentVersion ?? '');
    final relation = widget.identity.requiresProductMigration
        ? '迁移'
        : current == null
        ? '烧录'
        : release.version.compareTo(current) > 0
        ? '升级'
        : release.version.compareTo(current) < 0
        ? '降级'
        : '重新烧录';
    final remembered = _service.variantFor(widget.identity);
    final capacityChanged =
        remembered != null && remembered.flashBytes != variant.flashBytes;
    final migrationCapacityChanged =
        widget.identity.requiresProductMigration &&
        widget.identity.migrationFlashBytes != null &&
        widget.identity.migrationFlashBytes != variant.flashBytes;
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          icon: const Icon(Icons.warning_amber_rounded),
          title: Text('确认$relation至 ${release.tagName}？'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _VersionCard(
                  current: widget.identity.currentVersion ?? '未知',
                  target: release.tagName,
                ),
                const SizedBox(height: 12),
                Text('固件变体：${variant.label}'),
                const SizedBox(height: 8),
                _WarningBox(
                  text: widget.identity.isStarThermal
                      ? '星像通过串口 OTA 更新。请先备份照片和配置，升级期间保持供电与 USB 连接；设备重启后会自动核对身份和版本。'
                      : widget.identity.requiresProductMigration
                      ? migrationCapacityChanged
                            ? '首次迁移会格式化整个 LittleFS，清除旧照片、配置和校准；你选择的容量与原设备推荐容量不同，旧分区可能无法挂载，激活信息也可能无法自动恢复。请先完成备份。'
                            : '首次迁移会格式化整个 LittleFS，清除旧照片、配置和校准；仅在旧分区可挂载且激活信息有效时尝试恢复激活。请先完成备份。'
                      : capacityChanged
                      ? '你正在切换 2 MB / 8 MB Flash 分区。旧照片、配置或 LittleFS '
                            '可能无法读取，激活信息也可能无法自动恢复并需要重新激活；'
                            '必须确认真实 Flash 容量后再继续。'
                      : '固件切换可能迁移配置或使旧照片不可读。请先下载设备照片，并记录温度校准、'
                            '触摸校准和双光对齐参数。',
                ),
                const SizedBox(height: 10),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: backedUp,
                  onChanged: (value) =>
                      setDialogState(() => backedUp = value == true),
                  title: const Text('我已备份照片和重要参数，并确认 Flash 容量'),
                  controlAffinity: ListTileControlAffinity.leading,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton.icon(
              onPressed: backedUp
                  ? () => Navigator.pop(dialogContext, true)
                  : null,
              icon: const Icon(Icons.memory_rounded),
              label: Text('开始$relation'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _service.snapshot.value;
    final releases = _compatibleReleases(
      _catalog?.releases ?? const <FirmwareRelease>[],
    );
    final busy = _running || state.busy;
    final scheme = Theme.of(context).colorScheme;
    final serialConnected =
        widget.app.status == ConnectionStatus.connected &&
        widget.app.currentPort != null;
    final bootloader = _androidUsbState?.singleBootloader;
    final ambiguousAndroidTarget =
        (Platform.isAndroid && !widget.identity.isStarThermal) &&
            (_androidUsbState?.bootloaders.length ?? 0) > 1 ||
        ((Platform.isAndroid && !widget.identity.isStarThermal) &&
            serialConnected &&
            bootloader != null);
    final androidTargetAvailable =
        (!widget.identity.isStarThermal || serialConnected) &&
        (!(Platform.isAndroid && !widget.identity.isStarThermal) ||
            (serialConnected || bootloader != null) && !ambiguousAndroidTarget);
    return AlertDialog(
      icon: const Icon(Icons.developer_board_rounded),
      title: const Text('设备固件管理'),
      content: SizedBox(
        width: 660,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.identity.canFlash
                    ? '已识别 ${widget.identity.model} · '
                          '当前 ${widget.identity.currentVersion ?? '版本未知'}'
                    : widget.identity.reason,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                widget.identity.requiresProductMigration
                    ? '该设备将迁移到普通热成像统一固件；旧 v2.2 仅作为迁移来源，不参与统一版本排序。'
                    : '固件选择已锁定为 ${widget.identity.hardwareProfile?.name ?? '未知'} 板型，不能跨板型烧录。',
                style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 12),
              ),
              if ((Platform.isAndroid && !widget.identity.isStarThermal)) ...[
                const SizedBox(height: 14),
                _AndroidFirmwareConnectionCard(
                  serialConnected: serialConnected,
                  usbState: _androidUsbState,
                  error: _androidUsbError,
                  probing: _usbProbeInFlight,
                  requestingPermission: _requestingUsbPermission,
                  busy: busy,
                  onRefresh: _probeAndroidUsb,
                  onRequestPermission: _requestBootloaderPermission,
                ),
              ],
              const SizedBox(height: 16),
              if (_loading)
                const Center(child: CircularProgressIndicator())
              else if (_loadError != null) ...[
                _WarningBox(text: '读取固件版本失败：$_loadError'),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.tonalIcon(
                    onPressed: () => _load(force: true),
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('重试'),
                  ),
                ),
              ] else ...[
                DropdownButtonFormField<FirmwareRelease>(
                  initialValue: releases.contains(_selectedRelease)
                      ? _selectedRelease
                      : null,
                  decoration: InputDecoration(
                    labelText: widget.identity.requiresProductMigration
                        ? '目标统一固件版本（首次迁移）'
                        : '目标正式版本（可自由升级 / 降级）',
                    prefixIcon: Icon(Icons.new_releases_rounded),
                  ),
                  items: [
                    for (final release in releases)
                      DropdownMenuItem(
                        value: release,
                        child: Text(_releaseLabel(release)),
                      ),
                  ],
                  onChanged: busy
                      ? null
                      : (value) => setState(() => _selectedRelease = value),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<FirmwareVariant>(
                  initialValue: _availableVariants.contains(_selectedVariant)
                      ? _selectedVariant
                      : null,
                  decoration: InputDecoration(
                    labelText: 'Flash / 运行变体',
                    prefixIcon: Icon(Icons.memory_rounded),
                    helperText: widget.identity.requiresProductMigration
                        ? '已按原设备屏幕尺寸预选推荐变体，仍可手动选择另外两个 standard 变体'
                        : '旧固件未上报容量时必须由用户确认一次；选择会按设备序列号记住',
                  ),
                  hint: const Text('请选择真实硬件对应的变体'),
                  items: [
                    for (final variant in _availableVariants)
                      DropdownMenuItem(
                        value: variant,
                        child: Text(variant.label),
                      ),
                  ],
                  onChanged: busy
                      ? null
                      : (value) => setState(() => _selectedVariant = value),
                ),
                if (_selectedVariant == null) ...[
                  const SizedBox(height: 10),
                  const _WarningBox(
                    text: '不能从 UF2 文件大小推断 2 MB / 8 MB Flash。请选择原固件所用分区或查阅硬件资料。',
                  ),
                ],
                if (_catalog case final catalog?) ...[
                  const SizedBox(height: 10),
                  Text(
                    '版本信息：${catalog.sourceLabel}',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
              if (state.busy ||
                  state.phase == FirmwareUpdatePhase.completed ||
                  state.phase == FirmwareUpdatePhase.error) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: state.phase == FirmwareUpdatePhase.error
                        ? scheme.errorContainer
                        : scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(_phaseIcon(state.phase), size: 20),
                          const SizedBox(width: 8),
                          Expanded(child: Text(state.message ?? '正在处理…')),
                        ],
                      ),
                      if (state.progress != null) ...[
                        const SizedBox(height: 10),
                        LinearProgressIndicator(value: state.progress),
                      ] else if (state.busy) ...[
                        const SizedBox(height: 10),
                        const LinearProgressIndicator(),
                      ],
                    ],
                  ),
                ),
              ],
              if (!Platform.isAndroid && !Platform.isWindows) ...[
                const SizedBox(height: 14),
                const _WarningBox(
                  text: '自动烧录目前支持 Windows 和 Android；此平台只能查看正式版本。',
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (state.phase == FirmwareUpdatePhase.downloading)
          TextButton(
            onPressed: _service.cancelDownload,
            child: const Text('取消下载'),
          ),
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (!_automaticFirmwareFlashSupported)
          FilledButton.tonalIcon(
            onPressed: () => _service.openReleasePage(_selectedRelease),
            icon: const Icon(Icons.open_in_new_rounded),
            label: const Text('打开发布页'),
          )
        else
          FilledButton.icon(
            onPressed:
                !widget.identity.canFlash ||
                    _selectedRelease == null ||
                    _selectedVariant == null ||
                    busy ||
                    !androidTargetAvailable
                ? null
                : (Platform.isAndroid && !widget.identity.isStarThermal) &&
                      bootloader != null &&
                      !bootloader.hasPermission
                ? _requestBootloaderPermission
                : _startFlash,
            icon: Icon(
              (Platform.isAndroid && !widget.identity.isStarThermal) &&
                      bootloader != null &&
                      !bootloader.hasPermission
                  ? Icons.usb_rounded
                  : Icons.bolt_rounded,
            ),
            label: Text(
              (Platform.isAndroid && !widget.identity.isStarThermal) &&
                      bootloader != null &&
                      !bootloader.hasPermission
                  ? '授权 USB 磁盘'
                  : (Platform.isAndroid && !widget.identity.isStarThermal) &&
                        bootloader != null
                  ? '从 USB 磁盘继续烧录'
                  : _actionLabel(_selectedRelease),
            ),
          ),
      ],
    );
  }

  String _releaseLabel(FirmwareRelease release) {
    if (widget.identity.requiresProductMigration) {
      return '${release.tagName} · 迁移';
    }
    final current = AppVersion.tryParse(widget.identity.currentVersion ?? '');
    if (current == null) return release.tagName;
    final compared = release.version.compareTo(current);
    if (compared > 0) return '${release.tagName} · 升级';
    if (compared < 0) return '${release.tagName} · 降级';
    return '${release.tagName} · 当前版本 / 可重刷';
  }

  String _actionLabel(FirmwareRelease? release) {
    if (release == null) return '选择版本';
    if (widget.identity.requiresProductMigration) return '自动迁移';
    final current = AppVersion.tryParse(widget.identity.currentVersion ?? '');
    if (current == null) return '自动烧录';
    final compared = release.version.compareTo(current);
    if (compared > 0) return '自动升级';
    if (compared < 0) return '自动降级';
    return '重新烧录';
  }
}

class _AndroidFirmwareConnectionCard extends StatelessWidget {
  const _AndroidFirmwareConnectionCard({
    required this.serialConnected,
    required this.usbState,
    required this.error,
    required this.probing,
    required this.requestingPermission,
    required this.busy,
    required this.onRefresh,
    required this.onRequestPermission,
    this.identityWarning = 'USB 磁盘本身不能证明热成像型号；烧录仍以此前串口确认的设备身份和固件变体为准。',
  });

  final bool serialConnected;
  final AndroidFirmwareUsbState? usbState;
  final Object? error;
  final bool probing;
  final bool requestingPermission;
  final bool busy;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onRequestPermission;
  final String identityWarning;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bootloaders =
        usbState?.bootloaders ?? const <AndroidBootloaderDevice>[];
    final bootloader = bootloaders.length == 1 ? bootloaders.single : null;

    late final IconData icon;
    late final String title;
    late final String detail;
    var isError = false;
    if (error != null) {
      icon = Icons.error_outline_rounded;
      title = 'USB 阶段发生错误';
      detail = error
          .toString()
          .replaceFirst(RegExp(r'^Bad state:\s*'), '')
          .replaceFirst(RegExp(r'^StateError:\s*'), '');
      isError = true;
    } else if (usbState == null) {
      icon = Icons.usb_rounded;
      title = '正在检测 USB 设备';
      detail = '正在判断设备当前处于串口模式还是 RP2040 USB 磁盘模式。';
    } else if (!usbState!.usbHostSupported) {
      icon = Icons.usb_off_rounded;
      title = '此 Android 设备不支持 USB Host / OTG';
      detail = '无法直接访问 RP2040 Bootloader。';
      isError = true;
    } else if (bootloaders.length > 1) {
      icon = Icons.warning_amber_rounded;
      title = '检测到多个 RP2040 USB 磁盘';
      detail = '无法安全确定烧录目标，请只保留待烧录设备。';
      isError = true;
    } else if (serialConnected && bootloader != null) {
      icon = Icons.warning_amber_rounded;
      title = '同时检测到串口和 USB 磁盘';
      detail = '这通常表示连接了两台设备；为防止刷错，请断开无关设备。';
      isError = true;
    } else if (bootloader != null && !bootloader.hasPermission) {
      icon = Icons.lock_outline_rounded;
      title = '阶段 2/4 · 已检测到 RP2040 USB 磁盘';
      detail = '尚未获得此枚举实例的访问权限，请先完成系统 USB 授权。';
    } else if (bootloader != null) {
      icon = Icons.usb_rounded;
      title = '阶段 3/4 · RP2040 USB 磁盘已授权';
      detail = '可以验证 RPI-RP2 磁盘结构并继续写入 UF2。';
    } else if (serialConnected) {
      icon = Icons.settings_input_component_rounded;
      title = '阶段 1/4 · 串口设备已连接';
      detail = '开始后将发送 1200 波特率切换命令；若失败可手动进入 BOOTSEL。';
    } else {
      icon = Icons.usb_off_rounded;
      title = '未检测到可烧录设备';
      detail = '请连接串口设备，或让已确认的设备进入 RP2040 BOOTSEL 模式。';
    }

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isError ? scheme.errorContainer : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      detail,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (bootloader != null) ...[
            const SizedBox(height: 8),
            Text(
              'BOOTSEL ${bootloader.id}。$identityWarning',
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                onPressed: busy || probing ? null : onRefresh,
                icon: probing
                    ? const SizedBox.square(
                        dimension: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重新检测'),
              ),
              if (bootloader != null && !bootloader.hasPermission)
                FilledButton.tonalIcon(
                  onPressed: busy || requestingPermission
                      ? null
                      : onRequestPermission,
                  icon: requestingPermission
                      ? const SizedBox.square(
                          dimension: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.lock_open_rounded, size: 18),
                  label: Text(requestingPermission ? '等待系统授权' : '授权 USB 磁盘'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _VersionCard extends StatelessWidget {
  const _VersionCard({required this.current, required this.target});

  final String current;
  final String target;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Expanded(child: Text('当前 $current', textAlign: TextAlign.center)),
          const Icon(Icons.arrow_forward_rounded),
          Expanded(
            child: Text(
              '目标 $target',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: scheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WarningBox extends StatelessWidget {
  const _WarningBox({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, color: scheme.onErrorContainer),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: scheme.onErrorContainer, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}

IconData _phaseIcon(FirmwareUpdatePhase phase) => switch (phase) {
  FirmwareUpdatePhase.downloading => Icons.download_rounded,
  FirmwareUpdatePhase.waitingForBootloader => Icons.usb_rounded,
  FirmwareUpdatePhase.flashing => Icons.memory_rounded,
  FirmwareUpdatePhase.reconnecting => Icons.sync_rounded,
  FirmwareUpdatePhase.completed => Icons.verified_rounded,
  FirmwareUpdatePhase.error => Icons.error_outline_rounded,
  _ => Icons.info_outline_rounded,
};

import '../logging/app_log_service.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'cache.dart';
import 'client.dart';
import 'protocol.dart';
import 'restore.dart';
import 'stream_worker.dart';
import 'temperature_context.dart';
import 'usb_bridge.dart';
import 'calibration_service.dart';
import 'baud_settings.dart';

class SavedCbPhoto {
  final String path, id, serial;
  final Map<String, dynamic> metadata;
  SavedCbPhoto(this.path, this.id, this.serial, this.metadata);
  String get stem => path.substring(0, path.length - '.photo.json'.length);
}

class CbGalleryPhoto {
  final SavedCbPhoto saved;
  final Uint8List raw;
  final Float32List temperatures;
  final bool restoredFromCache;
  CbGalleryPhoto(
    this.saved,
    this.raw,
    this.temperatures,
    this.restoredFromCache,
  );
}

class StarThermalController extends ChangeNotifier {
  late final StarThermalClient client;
  final void Function(Map<String, dynamic>) onInfo;
  final void Function(Float32List, double, double, double) onTemperature;
  final LiveCurveSelection _curveSelection = LiveCurveSelection();
  int? liveCurveIndex;
  DateTime? parametersAcquiredAt;
  Completer<void>? _idle;
  final Map<String, CbGalleryPhoto> _gallery = {};
  Future<void> whenIdle() async {
    await _idle?.future;
  }

  bool busy = false, active = false, disposed = false;
  String? error;
  String status = '连接设备';
  Map<String, dynamic> info;
  Map<String, dynamic>? contextSnapshot;
  List<String> photoIds = [];
  Uint8List? latestY16;
  int frames = 0, crcErrors = 0, recoveries = 0;
  double fps = 0, ratio = 0;
  StreamWorker? _worker;
  Timer? _heartbeat;
  UsbBridge? bridge;
  StarThermalCalibration? calibration;
  bool _cancelCalibrationEntry = false;
  bool _resumeAfterCalibration = false;
  bool _calibrationRefreshPending = false;
  final Future<void> Function(Uint8List) writeBytes;
  final bool autoProbeBaud;
  final int maxAutoBaud;
  final int? cachedBaud;
  final int? manualBaud;
  final Future<void> Function(BaudQualification)? onBaudQualified;
  final Future<void> Function(int)? onManualBaudChanged;
  DateTime _lastFrame = DateTime.now();
  StarThermalController({
    required this.info,
    required this.onInfo,
    required this.onTemperature,
    required Future<void> Function(String) write,
    required this.writeBytes,
    required Future<void> Function(int) setBaud,
    required int baud,
    this.autoProbeBaud = false,
    this.maxAutoBaud = defaultStarThermalMaxAutoBaud,
    this.cachedBaud,
    this.manualBaud,
    this.onBaudQualified,
    this.onManualBaudChanged,
    bool tolerateBaud = defaultStarThermalBaudTolerance,
  }) {
    client = StarThermalClient(
      write: write,
      setHostBaud: setBaud,
      onStream: (b) => _worker?.feed(b),
      baud: baud,
      tolerateBaud: tolerateBaud,
    );
  }
  String get serial => info['thermalModuleSerialNumber']?.toString() ?? '';

  Future<StarThermalCalibration> beginCalibration(
    void Function(String, double?) progress,
  ) => AppLog.run(
    'device.starthermal.beginCalibration',
    'beginCalibration',
    () async {
      if (busy || disposed) throw StateError('设备忙，请稍候');
      busy = true;
      _idle = Completer<void>();
      error = null;
      _resumeAfterCalibration = active;
      _cancelCalibrationEntry = false;
      _changed();
      try {
        if (active) await _stop();
        _calibrationRefreshPending = _resumeAfterCalibration;
        if (_cancelCalibrationEntry) throw CalibrationCancelled();
        status = '正在进入 USB 校准';
        final transport = bridge = UsbBridge(
          write: writeBytes,
          onChanged: _changed,
        );
        client.exclusiveFeed = transport.feed;
        await transport.begin();
        if (_cancelCalibrationEntry) throw CalibrationCancelled();
        latestY16 = null;
        fps = 0;
        final root = await starthermalDirectory();
        final historyDirectory = Directory(
          '${root.path}/calibration/${deviceCacheKey(serial)}',
        );
        final session = calibration = StarThermalCalibration(
          usb: transport,
          historyDirectory: historyDirectory,
          directory: Directory(
            '${historyDirectory.path}/${DateTime.now().microsecondsSinceEpoch}',
          ),
          serial: serial,
          baud: client.baud,
          onProgress: progress,
        );
        await session.initialize();
        status = 'USB 校准中，实时热像已暂停';
        _changed();
        return session;
      } catch (e) {
        error = '$e';
        if (bridge == null && !_calibrationRefreshPending) {
          _releaseCalibration();
        }
        _changed();
        rethrow;
      }
    },
  );

  void cancelCalibrationWork() {
    AppLog.info('device.starthermal.calibration', '请求取消校准');
    _cancelCalibrationEntry = true;
    calibration?.cancel();
  }

  void _releaseCalibration() {
    calibration = null;
    busy = false;
    if (_idle?.isCompleted == false) _idle!.complete();
    _idle = null;
    _changed();
  }

  Future<void> endCalibration() => AppLog.run(
    'device.starthermal.endCalibration',
    'endCalibration',
    () async {
      final transport = bridge;
      if (disposed) return;
      if (transport == null && !_calibrationRefreshPending) return;
      status = '正在恢复热像和测温参数';
      _changed();
      // Failure leaves ownership intact so a retry cannot reuse a live buffer.
      if (transport != null) {
        if (transport.disconnected) {
          transport.close();
          client.exclusiveFeed = null;
          bridge = null;
          error = '模组已断开；校准会话失效，请重新连接并核对校准数据';
          _releaseCalibration();
          return;
        }
        await transport.end();
        transport.close();
        client.exclusiveFeed = null;
        bridge = null;
        _calibrationRefreshPending = true;
      }
      await client.drain();
      await _refresh();
      if (_resumeAfterCalibration && !disposed) await _start();
      _calibrationRefreshPending = false;
      _releaseCalibration();
    },
  );

  void _changed() {
    AppLog.status(
      'device.starthermal.state',
      '$busy/$active',
      message: '$status; ${error ?? ""}',
      error: error != null,
    );
    if (!disposed) notifyListeners();
  }

  Future<T> _operation<T>(Future<T> Function() action) async {
    if (busy || disposed) throw StateError('设备忙，请稍候');
    busy = true;
    _idle = Completer<void>();
    error = null;
    _changed();
    try {
      return await action();
    } catch (e, stack) {
      AppLog.error('device.starthermal.operation', e, stack);
      error = e.toString();
      rethrow;
    } finally {
      busy = false;
      _idle?.complete();
      _idle = null;
      _changed();
    }
  }

  Future<void> initialize() => _operation(() async {
    final initialBaud = client.baud;
    if (manualBaud != null) {
      await client.changeBaud(manualBaud!);
    } else if (autoProbeBaud) {
      await _selectStableBaud();
    }
    try {
      await _refresh();
      await _start();
    } catch (error) {
      if (!client.tolerateBaud ||
          !client.baudConfirmed ||
          client.closed ||
          disposed ||
          client.baud == initialBaud) {
        rethrow;
      }
      AppLog.warning(
        'device.starthermal.baud',
        '容忍模式所选 ${client.baud} bps 无法完成初始化，尝试恢复 $initialBaud bps：$error',
      );
      await client.changeBaud(initialBaud, allowPartial: false);
      if (manualBaud != null) await onManualBaudChanged?.call(initialBaud);
      await _refresh();
      await _start();
    }
  });

  Future<void> _selectStableBaud() async {
    final candidates = starThermalAutoBaudCandidates(maxAutoBaud);
    var selected = 115200;
    if (!client.tolerateBaud &&
        isCachedStarThermalBaudAllowed(cachedBaud, maxAutoBaud)) {
      final cached = await client.qualifyBaud(cachedBaud!, samples: 1);
      if (cached.stable) {
        selected = cached.baud;
        await onBaudQualified?.call(cached);
        return;
      }
      await client.changeBaud(115200);
    }
    for (final candidate in candidates) {
      final result = await client.qualifyBaud(candidate);
      await onBaudQualified?.call(result);
      if (!result.accepted) {
        await client.changeBaud(selected);
        break;
      }
      selected = candidate;
    }
  }

  Future<void> _readInfo() async {
    info = (await client.request('GetSysInfo')).object;
    if (isStarThermalInfo(info)) info['deviceModel'] = 'StarThermal';
    if (!isStarThermalInfo(info) || serial.isEmpty) {
      throw const FormatException('设备身份无效');
    }
    onInfo(info);
  }

  Future<Map<String, dynamic>> _snapshot() async {
    await _readInfo();
    final root = await starthermalDirectory();
    final key = deviceCacheKey(serial);
    final crc = info['curvesCrc32'];
    if (info['curvesReady'] != true ||
        crc is! String ||
        !RegExp(r'^[0-9A-F]{8}$').hasMatch(crc)) {
      throw DeviceApiError('NOT_READY: 曲线尚未就绪');
    }
    final cache = File('${root.path}/devices/$key/curves-$crc.json');
    Map<String, dynamic> curves;
    Uint8List blob;
    try {
      final stored = await readChecked(cache);
      if (stored['serial'] != serial) throw const FormatException('缓存设备不符');
      curves = (stored['metadata'] as Map).cast<String, dynamic>();
      blob = base64Decode(stored['binary'] as String);
      validateCurves(curves, blob, crc);
    } catch (_) {
      final response = await client.request('GetCurves');
      curves = response.object;
      blob = response.binary;
      validateCurves(curves, blob, crc);
      await saveChecked(cache, {
        'serial': serial,
        'metadata': curves,
        'binary': base64Encode(blob),
      });
    }
    final nuc = await client.request('GetNucData');
    if (nuc.object['width'] != 120 ||
        nuc.object['height'] != 92 ||
        nuc.binary.length != 44160 ||
        nuc.object['layout'] != 'kmap-u16le-then-reference-i16le') {
      throw const FormatException('NUC 格式错误');
    }
    final data = ByteData.sublistView(nuc.binary);
    var sum = 0;
    for (var i = 22080; i < 44160; i += 2) {
      sum += data.getInt16(i, Endian.little);
    }
    if (sum ~/ 11040 != nuc.object['average_reference']) {
      throw const FormatException('NUC 参考均值错误');
    }
    final parameters = (await client.request('GetSensorParams')).object;
    if (parameters['sequence'] != nuc.object['sequence']) {
      throw SessionChanged();
    }
    final settings = (await client.request('GetSettings')).object;
    final snapshot = <String, dynamic>{
      'schema': 1,
      'capturedAt': DateTime.now().toUtc().toIso8601String(),
      'device': info,
      'session_id': client.sessionId,
      'boot_id': client.bootId,
      'average_reference': nuc.object['average_reference'],
      'nuc': nuc.object,
      'nuc_binary': base64Encode(nuc.binary),
      'parameters': parameters,
      'settings': settings['settings'],
      'measurements': settings['measurements'],
      'curves': curves,
      'curves_binary': base64Encode(blob),
    };
    await saveChecked(File('${root.path}/devices/$key/latest.json'), {
      'serial': serial,
      'baud': client.baud,
      'context': snapshot,
    });
    parametersAcquiredAt = DateTime.now();
    contextSnapshot = snapshot;
    return snapshot;
  }

  Future<void> _refresh() async {
    status = '读取设备参数';
    _changed();
    await client.begin();
    try {
      await _snapshot();
    } finally {
      await client.end();
    }
  }

  Future<void> refresh() => _operation(() async {
    final resume = active;
    if (active) await _stop();
    try {
      await _refresh();
    } finally {
      if (resume && !disposed) await _start();
    }
  });
  Future<void> changeBaud(int baud) => _operation(() async {
    final resume = active;
    if (active) await _stop();
    try {
      await client.changeBaud(baud);
      await onManualBaudChanged?.call(baud);
    } finally {
      if (resume && client.baudConfirmed && !client.closed && !disposed) {
        await _start();
      }
    }
  });
  Future<void> toggleStream() => _operation(() async {
    if (active) {
      await _stop();
    } else {
      recoveries = 0;
      await _refresh();
      await _start();
    }
  });
  Future<void> stopStream() async {
    if (busy || !active) return;
    await _operation(_stop);
  }

  Future<void> _start() async {
    if (disposed) return;
    _worker?.dispose();
    final worker = _worker = StreamWorker();
    final snapshot = contextSnapshot;
    if (snapshot == null) throw StateError('请先获取设备参数');
    final selection = _curveSelection.select(snapshot);
    liveCurveIndex = selection.index;
    await worker.start(selection.curve, selection.context, (frame) {
      if (disposed || !active) return;
      if (frame['error'] != null) {
        error = '${frame['error']}';
        _changed();
        return;
      }
      latestY16 = frame['y16'] as Uint8List;
      frames = frame['frames'] as int;
      crcErrors = frame['errors'] as int;
      fps = frame['fps'] as double;
      ratio = frame['ratio'] as double;
      _lastFrame = DateTime.now();
      onTemperature(
        frame['temperatures'] as Float32List,
        frame['max'] as double,
        frame['min'] as double,
        frame['avg'] as double,
      );
      _changed();
    });

    try {
      await client.once('StartY16Stream BP64');
    } catch (_) {
      worker.dispose();
      rethrow;
    }
    active = true;
    _lastFrame = DateTime.now();
    status = '实时投屏';
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!active || disposed) return;
      unawaited(
        client.write('Y16KeepAlive\n').catchError((Object e) {
          error = '$e';
          _changed();
        }),
      );
      // Automatic shutter calibration can pause output for several seconds.
      if (!busy && DateTime.now().difference(_lastFrame).inSeconds >= 8) {
        unawaited(
          _operation(() async {
            await _stop();
            if (++recoveries > 3) throw StateError('投屏恢复失败，请重新连接');
            await _refresh();
            await _start();
          }).catchError((Object _) {}),
        );
      }
    });
    _changed();
  }

  Future<void> _stop() async {
    _heartbeat?.cancel();
    active = false;
    try {
      await client.stop();
    } finally {
      _worker?.dispose();
      _worker = null;
      status = '投屏已停止';
      _changed();
    }
  }

  Future<List<String>> _list() async {
    final response = await client.request('GetPicList');
    final entries = response.json as List;
    final ids = entries.map((e) => (e as Map)['id'] as String).toList();
    if (ids.any((id) => !RegExp(r'^[0-9A-F]{8}$').hasMatch(id)) ||
        ids.toSet().length != ids.length) {
      throw const FormatException('照片列表格式错误');
    }
    return ids;
  }

  Future<void> refreshList() => _operation(() async {
    if (active) await _stop();
    // An ID can be reused after deletion. Only the current list generation may
    // reuse a resource without asking the device for its complete contents.
    _gallery.clear();
    await client.begin();
    try {
      photoIds = await _list();
      status = '${photoIds.length} 张设备照片';
    } finally {
      await client.end();
    }
  });

  Future<CbGalleryPhoto> fetchGalleryPhoto(String id) async {
    if (!RegExp(r'^[0-9A-F]{8}$').hasMatch(id)) throw ArgumentError('无效照片 ID');
    final cached = _gallery[id];
    if (cached != null) return cached;
    return _operation(() async {
      if (active) await _stop();
      late Map<String, dynamic> snapshot, metadata;
      late Uint8List pixels;
      await client.begin();
      try {
        snapshot = await _snapshot();
        final r = await client.request('GetPicWithID $id');
        metadata = r.object;
        pixels = r.binary;
        if (metadata['id'] != id ||
            metadata['width'] != 120 ||
            metadata['height'] != 90 ||
            metadata['pixel_format'] != 'i16le' ||
            metadata['pixel_domain'] != 'nuc-corrected-pre-stripe' ||
            metadata['curve_index'] is! int ||
            pixels.length != 21600) {
          throw const FormatException('照片格式错误');
        }
      } finally {
        await client.end();
      }
      // Compare the complete validated resource and effective render context.
      // Prefix hashes cannot identify StarThermal files and must never cancel RX.
      final signature = sha256
          .convert(
            utf8.encode(
              jsonEncode({
                'serial': serial,
                'metadata': metadata,
                'pixels': base64Encode(pixels),
                'context': contextValues(snapshot).toList(),
                'curves': snapshot['device']['curvesCrc32'],
              }),
            ),
          )
          .toString();
      final root = await starthermalDirectory();
      final folder = Directory(
        '${root.path}/downloads/${deviceCacheKey(serial)}/cache/$signature',
      );
      final file = File('${folder.path}/$id.photo.json');
      await saveChecked(File('${folder.path}/context.json'), snapshot);
      await saveChecked(file, {
        'serial': serial,
        'metadata': metadata,
        'y16': base64Encode(pixels),
      });
      final photo = SavedCbPhoto(file.path, id, serial, metadata);
      final decodedFile = File('${photo.stem}.decoded.json');
      Float32List? temperatures;
      var diskHit = false;
      try {
        final decoded = await readChecked(decodedFile);
        final values = decoded['centiC'] as List;
        if (decoded['content'] != signature ||
            values.length != 10800 ||
            values.any((v) => v is! int || v < -32768 || v > 32767)) {
          throw const FormatException('温度缓存无效');
        }
        temperatures = Float32List.fromList(
          values.map((v) => (v as int) / 100).toList(),
        );
        diskHit = true;
      } catch (_) {
        final restored = await restoreSaved(photo);
        temperatures = Float32List.fromList(
          restored.centiC.map((v) => v / 100).toList(),
        );
        await saveChecked(decodedFile, {
          'content': signature,
          'centiC': restored.centiC.toList(),
        });
      }
      final result = CbGalleryPhoto(
        photo,
        await file.readAsBytes(),
        temperatures,
        diskHit,
      );
      _gallery[id] = result;
      return result;
    });
  }

  Future<void> deletePhotos(List<String> ids) => _operation(() async {
    if (ids.any((id) => !RegExp(r'^[0-9A-F]{8}$').hasMatch(id))) {
      throw ArgumentError('无效照片 ID');
    }
    final resume = active;
    if (active) await _stop();
    await client.begin();
    try {
      for (final id in ids) {
        final r = await client.request('DeletePicWithID $id');
        if (r.object['id'] != id || r.object['deleted'] is! bool) {
          throw const FormatException('删除响应错误');
        }
        _gallery.remove(id);
      }
      photoIds = await _list();
      status = '删除完成，本地下载保留';
    } finally {
      await client.end();
      if (resume && !disposed) await _start();
    }
  });

  @override
  void dispose() {
    disposed = true;
    active = false;
    _heartbeat?.cancel();
    _worker?.dispose();
    bridge?.close();
    _releaseCalibration();
    client.close();
    super.dispose();
  }
}

Future<List<SavedCbPhoto>> listSavedPhotos() async {
  final root = await starthermalDirectory();
  final documents = await getApplicationDocumentsDirectory();
  // Keep downloads from the first integration readable, without a third tab.
  final directories = [
    Directory('${root.path}/downloads'),
    Directory(
      '${documents.path}/BananaThermal/$legacyStarThermalModel/downloads',
    ),
    Directory('${root.parent.path}/$legacyStarThermalModel/downloads'),
  ];
  final photos = <SavedCbPhoto>[];
  for (final directory in directories) {
    if (!await directory.exists()) continue;
    await for (final file in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (file is! File || !file.path.endsWith('.photo.json')) continue;
      try {
        final data = await readChecked(file);
        final meta = (data['metadata'] as Map).cast<String, dynamic>();
        photos.add(
          SavedCbPhoto(
            file.path,
            meta['id'] as String,
            data['serial'] as String,
            meta,
          ),
        );
      } catch (_) {
        /* Unverified files never enter the gallery. */
      }
    }
  }
  photos.sort((a, b) => b.path.compareTo(a.path));
  return photos;
}

Future<CbGalleryPhoto> loadSavedGalleryPhoto(String path) async {
  final data = await readChecked(File(path));
  final metadata = (data['metadata'] as Map).cast<String, dynamic>();
  final photo = SavedCbPhoto(
    path,
    metadata['id'] as String,
    data['serial'] as String,
    metadata,
  );
  final restored = await restoreSaved(photo);
  return CbGalleryPhoto(
    photo,
    await File(path).readAsBytes(),
    Float32List.fromList(restored.centiC.map((v) => v / 100).toList()),
    false,
  );
}

Future<RestoredPhoto> restoreSaved(SavedCbPhoto photo) async {
  final data = await readChecked(File(photo.path));
  final snapshot = await readChecked(
    File('${File(photo.path).parent.path}/context.json'),
  );
  if (snapshot['device']['thermalModuleSerialNumber'] != data['serial']) {
    throw const FormatException('照片与参数设备不符');
  }
  final curves = (snapshot['curves'] as Map).cast<String, dynamic>();
  final blob = base64Decode(snapshot['curves_binary'] as String);
  validateCurves(curves, blob, snapshot['device']['curvesCrc32'] as String);
  final index = (data['metadata'] as Map)['curve_index'] as int;
  final far = snapshot['settings']['distance_mode'] == 'far';
  if (index < 0 ||
      index >= curves['node_count'] ||
      curves['nodes'][index][far ? 'far_valid' : 'near_valid'] != true) {
    throw const FormatException('照片对应曲线不可用');
  }
  final offset = index * 2400 + (far ? 1200 : 0);
  final y16 = base64Decode(data['y16'] as String);
  final curve = Uint8List.fromList(blob.sublist(offset, offset + 1200));
  final result = await Isolate.run(() {
    final restored = restorePhoto(y16, curve, snapshot);
    return (restored, img.encodePng(img.decodeBmp(restored.bmp)!));
  });
  final restored = result.$1;
  await atomicWrite(File('${photo.stem}.png'), result.$2);
  await atomicWrite(File('${photo.stem}.bmp'), restored.bmp);
  final csv = StringBuffer('x,y,temperature_c\n');
  for (var i = 0; i < 10800; i++) {
    csv.writeln(
      '${i % 120},${i ~/ 120},${(restored.centiC[i] / 100).toStringAsFixed(2)}',
    );
  }
  await atomicWrite(File('${photo.stem}.csv'), utf8.encode(csv.toString()));
  return restored;
}

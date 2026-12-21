import 'dart:ffi';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum MobileAiBackend { cpu, gpu }

/// Report the backend that actually ran, including a failed GPU attempt.
String mobilePreviewLabel(String? device, {required bool fallback}) =>
    switch (device) {
      'gpu' => 'GPU 精细',
      'cpu' => fallback ? 'CPU 轻量（回退）' : 'CPU 轻量',
      _ => '',
    };

class MobileAiSettings {
  static bool get supported => Abi.current() == Abi.androidArm64;
  static const key = 'ai.mobile.preferredBackend';
  static final preferred = ValueNotifier(MobileAiBackend.gpu);

  static void load(SharedPreferences prefs) {
    preferred.value = prefs.getString(key) == 'cpu'
        ? MobileAiBackend.cpu
        : MobileAiBackend.gpu;
  }

  static Future<void> select(MobileAiBackend value) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(key, value.name)) throw StateError('无法保存处理器设置');
    preferred.value = value;
  }
}

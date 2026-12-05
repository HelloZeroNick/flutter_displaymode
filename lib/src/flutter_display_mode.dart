import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'model/display_mode.dart';
import 'ohos/ohos_display_mode.dart';

/// 平台分派：Android 走 MethodChannel（原生 DisplayManager），
/// 鸿蒙走本插件自带的 FFI 实现（不需要 ArkTS/NAPI 桥）。
///
/// 两者对外语义一致：`supported` 总是把 [DisplayMode.auto] 放在首位，
/// `preferred` 在未手动设置时返回 [DisplayMode.auto]。
class FlutterDisplayMode {
  const FlutterDisplayMode._();

  static const MethodChannel _channel = MethodChannel('flutter_display_mode');

  /// 用 operatingSystem 比较而不是 `Platform.isOhos`：后者只存在于鸿蒙的 Dart
  /// 分支，用字符串比较可以让本包在标准 Dart SDK 上也能通过分析（Android 分支不受影响）。
  static bool get _isOhos => Platform.operatingSystem == 'ohos';

  /// [supported] returns all the modes that can be set as the preferred mode.
  /// This always returns [DisplayMode.auto] as one of the modes.
  static Future<List<DisplayMode>> get supported async {
    if (_isOhos) {
      final List<DisplayMode> modes =
          await OhosDisplayMode.instance.supported;
      return <DisplayMode>[DisplayMode.auto, ...modes];
    }
    final List<dynamic> rawModes =
        (await _channel.invokeMethod<List<dynamic>>('getSupportedModes'))!;
    final List<DisplayMode> modes = rawModes.map((dynamic i) {
      final Map<String, dynamic> item =
          (i as Map<dynamic, dynamic>).cast<String, dynamic>();
      return DisplayMode.fromJson(item);
    }).toList();
    modes.insert(0, DisplayMode.auto);
    return modes;
  }

  /// [active] fetches the currently active mode. This is not always the
  /// preferred mode set by [setPreferredMode]. It can be altered by the
  /// system based on the display settings.
  static Future<DisplayMode> get active async {
    if (_isOhos) {
      return OhosDisplayMode.instance.active;
    }
    final Map<dynamic, dynamic> mode =
        (await _channel.invokeMethod<Map<dynamic, dynamic>>('getActiveMode'))!;

    return DisplayMode.fromJson(mode.cast<String, dynamic>());
  }

  /// [preferred] returns the currently preferred mode. If not manually set
  /// with [setPreferredMode] then it will be [DisplayMode.auto].
  static Future<DisplayMode> get preferred async {
    if (_isOhos) {
      return OhosDisplayMode.instance.preferred;
    }
    final Map<dynamic, dynamic> mode = (await _channel
        .invokeMethod<Map<dynamic, dynamic>>('getPreferredMode'))!;

    return DisplayMode.fromJson(mode.cast<String, dynamic>());
  }

  /// [setPreferredMode] changes the preferred mode. It is upto the system
  /// to use this. Sometimes system can choose not switch to this based on
  /// internal heuristics. Check [active] to see if it actually switches.
  static Future<void> setPreferredMode(DisplayMode mode) async {
    if (_isOhos) {
      return OhosDisplayMode.instance.setPreferredMode(mode);
    }
    return await _channel.invokeMethod<void>(
      'setPreferredMode',
      <String, dynamic>{'mode': mode.id},
    );
  }

  /// [setHighRefreshRate] changes preferred mode to highest refresh rate
  /// available maintaining current resolution
  static Future<void> setHighRefreshRate() async {
    final List<DisplayMode> modes = await supported;
    final DisplayMode activeMode = await active;

    DisplayMode newMode = activeMode;
    for (final DisplayMode mode in modes) {
      if (mode.height == newMode.height &&
          mode.width == newMode.width &&
          mode.refreshRate > newMode.refreshRate) {
        newMode = mode;
      }
    }

    await setPreferredMode(newMode);
  }

  /// [setLowRefreshRate] changes preferred mode to lowest refresh rate
  /// available maintaining current resolution
  static Future<void> setLowRefreshRate() async {
    final List<DisplayMode> modes = await supported;
    final DisplayMode activeMode = await active;

    DisplayMode newMode = activeMode;
    for (final DisplayMode mode in modes) {
      if (mode.height == newMode.height &&
          mode.width == newMode.width &&
          mode.refreshRate < newMode.refreshRate) {
        newMode = mode;
      }
    }

    await setPreferredMode(newMode);
  }
}

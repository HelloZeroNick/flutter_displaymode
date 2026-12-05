import 'dart:ffi';

/// `libdisplay_mode.so` 的 FFI 绑定。
///
/// 该库由本插件的 `ohos/src/main/cpp/` 编译产出，随 HAR 合并进 HAP 的
/// `libs/<abi>/`，因此可以直接按名字加载，不需要 NAPI/ArkTS 中转。
///
/// 所有函数都是标量进出、无阻塞，可以安全地在 Flutter 主 isolate 上调用；
/// 唯一"重"的工作（每帧续约 vsync）在 native 的 vsync 线程里自循环，与 Dart 无关。
typedef _SetRateNative = Int32 Function(Int32 rate);
typedef _SetRate = int Function(int rate);

typedef _Int64GetterNative = Int64 Function();
typedef _Int64Getter = int Function();

typedef _Int32GetterNative = Int32 Function();
typedef _Int32Getter = int Function();

typedef _Uint64GetterNative = Uint64 Function();
typedef _Uint64Getter = int Function();

/// 能力位：可向系统请求期望档位（`OH_NativeVSync_SetExpectedFrameRateRange`，API 20+）。
const int kCapabilityRateRange = 0x1;

/// 能力位：可读回 vsync 周期。
const int kCapabilityPeriod = 0x2;

/// native 侧函数表。构造代价只有一次 `dlopen` + 十次 `dlsym`，故进程内缓存。
class DisplayModeFfi {
  DisplayModeFfi._(DynamicLibrary library)
      : _setRate = library.lookupFunction<_SetRateNative, _SetRate>('fdhr_set_rate'),
        _periodNs = library.lookupFunction<_Int64GetterNative, _Int64Getter>('fdhr_period_ns'),
        _capability = library.lookupFunction<_Int32GetterNative, _Int32Getter>('fdhr_capability'),
        _needsRestart = library.lookupFunction<_Int32GetterNative, _Int32Getter>('fdhr_needs_restart'),
        _refreshRate = library.lookupFunction<_Int32GetterNative, _Int32Getter>('fdhr_refresh_rate'),
        _displayWidth = library.lookupFunction<_Int32GetterNative, _Int32Getter>('fdhr_display_width'),
        _displayHeight = library.lookupFunction<_Int32GetterNative, _Int32Getter>('fdhr_display_height'),
        _callbacks = library.lookupFunction<_Uint64GetterNative, _Uint64Getter>('fdhr_callbacks');

  /// 加载本插件的 native 库；加载失败返回 `null`（非鸿蒙平台、或未打包进产物）。
  static DisplayModeFfi? tryLoad() {
    if (_loaded) {
      return _instance;
    }
    _loaded = true;
    try {
      _instance = DisplayModeFfi._(DynamicLibrary.open('libdisplay_mode.so'));
    } on Object {
      // 非 ohos 平台，或插件未随壳工程编译（例如纯 Dart 单测环境）。
      _instance = null;
    }
    return _instance;
  }

  static bool _loaded = false;
  static DisplayModeFfi? _instance;

  final _SetRate _setRate;
  final _Int64Getter _periodNs;
  final _Int32Getter _capability;
  final _Int32Getter _needsRestart;
  final _Int32Getter _refreshRate;
  final _Int32Getter _displayWidth;
  final _Int32Getter _displayHeight;
  final _Uint64Getter _callbacks;

  /// 请求期望档位；[rate] 为 0 时撤销请求。返回 0 表示成功。
  int setRate(int rate) => _setRate(rate);

  /// 最近一次回调观测到的 vsync 周期（纳秒）；无连接时 -1。
  int periodNs() => _periodNs();

  /// 能力位，见 [kCapabilityRateRange] / [kCapabilityPeriod]。
  int capability() => _capability();

  /// 上一次续约失败后置位，需要重建连接。
  bool needsRestart() => _needsRestart() != 0;

  /// 当前面板刷新率（Hz）；读取失败返回 -1。
  int refreshRate() => _refreshRate();

  int displayWidth() => _displayWidth();

  int displayHeight() => _displayHeight();

  /// 累计 vsync 回调次数，仅用于诊断。
  int callbacks() => _callbacks();
}

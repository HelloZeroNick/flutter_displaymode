import 'package:flutter/widgets.dart';

import '../model/display_mode.dart';
import 'display_mode_ffi.dart';

/// 鸿蒙（OpenHarmony / HarmonyOS NEXT）上的显示模式实现。
///
/// 与 Android 实现的语义对齐，但机制完全不同：
///
/// * Android 通过 MethodChannel 让 `DisplayManager` 直接切 mode；
/// * 鸿蒙没有对应的"切 mode"概念。能做的只有一件事——持续向系统**请求**一个期望
///   刷新率档位（`OH_NativeVSync_SetExpectedFrameRateRange` + 每帧续约），由系统决定
///   是否采纳。所以这里把"设置 mode"实现为"请求档位"，并如实回报实际生效值。
///
/// 全部逻辑都在 Dart：native 侧（`libdisplay_mode.so`）只负责维持 vsync 自循环这一件
/// Dart 做不到的事（详见 `ohos/src/main/cpp/display_mode.c` 注释）。
///
/// 关于 `supported`：鸿蒙 NDK **没有**"枚举全部支持档位"的 API（ArkTS 的
/// `display.supportedRefreshRates` 只在 ArkTS 侧存在，API 20+）。所以这里用**实测探测**：
/// 依次请求候选档位、读回真实 vsync 周期，只有被系统真正采纳的才计入 supported。
/// 结果会缓存，避免每次调用都扰动面板。
class OhosDisplayMode {
  OhosDisplayMode._();

  /// 进程内唯一实例。持有 vsync 连接状态与档位缓存，必须是单例。
  static final OhosDisplayMode instance = OhosDisplayMode._();

  /// 候选档位梯度。探测时逐个请求，命中才算"支持"。
  ///
  /// 只覆盖消费级屏幕常见档位：主流 60/90/120，少数平板 144/165；30 用于低端 LTPO。
  /// 探测一个档位约花 [_sampleDelay]；6 个候选全跑一遍约 0.7s，只在首次调用时发生。
  static const List<int> _candidateRates = <int>[30, 60, 90, 120, 144, 165];

  /// 单次采样前的等待时间。面板换档要花若干帧，取值要保证最低档（30Hz）也有
  /// 至少 3 帧余量，同时让整轮探测不至于久到被用户察觉。
  static const Duration _sampleDelay = Duration(milliseconds: 120);

  /// 判定"请求值即实际值"的容差（Hz）。面板上报为整数，允许 ±2 抖动。
  static const int _tolerance = 2;

  DisplayModeFfi? get _ffi => DisplayModeFfi.tryLoad();

  bool get isAvailable => _ffi != null;

  /// 已探测到的档位（升序）。`null` 表示尚未探测。
  List<int>? _supportedCache;

  /// 用户选择的档位：0 表示跟随系统（不请求），否则为具体 Hz。
  int _selected = 0;

  /// 已成功下发的档位，用于去重。-1 表示还没下发过，保证首次一定真实执行一次。
  int _applied = -1;

  /// 应用是否在前台。后台一律撤销请求，避免无谓耗电。
  bool _foreground = true;

  bool _observing = false;

  // ==================== 公共 API（与 Android 语义对齐）====================

  Future<List<DisplayMode>> get supported async {
    final List<int> rates = await _probeSupported();
    final int width = _ffi?.displayWidth() ?? 0;
    final int height = _ffi?.displayHeight() ?? 0;
    final List<DisplayMode> modes = <DisplayMode>[];
    for (int index = 0; index < rates.length; index++) {
      modes.add(
        DisplayMode(
          id: index + 1,
          width: width < 0 ? 0 : width,
          height: height < 0 ? 0 : height,
          refreshRate: rates[index].toDouble(),
        ),
      );
    }
    return modes;
  }

  Future<DisplayMode> get active async {
    final DisplayModeFfi? ffi = _ffi;
    if (ffi == null) {
      return DisplayMode.auto;
    }
    final List<int> rates = await _probeSupported();
    final int measured = _measureNow(ffi);
    final int width = ffi.displayWidth();
    final int height = ffi.displayHeight();
    int id = rates.indexOf(measured) + 1;
    if (id == 0) {
      // 实测值不在已探测集合里（例如刚从 60 切到 120 的过渡帧）：取最接近的一档。
      id = _closestId(rates, measured);
    }
    return DisplayMode(
      id: id,
      width: width < 0 ? 0 : width,
      height: height < 0 ? 0 : height,
      refreshRate: (measured > 0 ? measured : (id > 0 ? rates[id - 1] : 0))
          .toDouble(),
    );
  }

  Future<DisplayMode> get preferred async {
    if (_selected == 0) {
      return DisplayMode.auto;
    }
    final List<int> rates = await _probeSupported();
    final int id = rates.indexOf(_selected) + 1;
    if (id == 0) {
      // 之前选的档位在当前屏幕上已不存在（换屏 / 折叠）：视为跟随系统。
      return DisplayMode.auto;
    }
    final DisplayModeFfi? ffi = _ffi;
    final int width = ffi?.displayWidth() ?? 0;
    final int height = ffi?.displayHeight() ?? 0;
    return DisplayMode(
      id: id,
      width: width < 0 ? 0 : width,
      height: height < 0 ? 0 : height,
      refreshRate: _selected.toDouble(),
    );
  }

  /// 请求目标档位。[mode] 的 [DisplayMode.id] 即 [supported] 返回列表中的序号
  /// （0 = 跟随系统）。
  Future<void> setPreferredMode(DisplayMode mode) async {
    if (mode.id == 0) {
      _selected = 0;
      _apply();
      return;
    }
    final List<int> rates = await _probeSupported();
    final int index = mode.id - 1;
    if (index < 0 || index >= rates.length) {
      throw RangeError.range(mode.id, 0, rates.length, 'mode.id');
    }
    _selected = rates[index];
    _ensureObserving();
    _apply();
  }

  /// 撤销当前请求并清空缓存（换屏或需要重新探测时调用）。
  void reset() {
    _selected = 0;
    _applied = -1;
    _supportedCache = null;
    _ffi?.setRate(0);
  }

  // ==================== 内部 ====================

  void _ensureObserving() {
    if (_observing) {
      return;
    }
    // Flutter 3.10+ 的 instance 非空；纯 Dart 环境（无绑定）下 addObserver 才是问题所在，
    // 因此这里只对生命周期订阅做保护。
    final WidgetsBinding binding = WidgetsBinding.instance;
    binding.addObserver(_lifecycleObserver);
    _observing = true;
    // 冷启动进入设置页时应用已在前台，这里补一次初值。
    _foreground = binding.lifecycleState == null ||
        binding.lifecycleState == AppLifecycleState.resumed;
  }

  void _onLifecycleChanged(AppLifecycleState state) {
    final bool foreground = state == AppLifecycleState.resumed;
    if (_foreground == foreground) {
      return;
    }
    _foreground = foreground;
    if (foreground) {
      // 折叠/展开、切换内外屏常伴随一次后台往返，回来时重新探测一次。
      _supportedCache = null;
    }
    _apply();
  }

  late final WidgetsBindingObserver _lifecycleObserver =
      _OhosLifecycleObserver(_onLifecycleChanged);

  /// 真正的下发点。合成规则与 PuraPily 的 HighRefreshService 一致：
  /// 只在「前台 + 用户明确选了档位」时请求，其余一律撤销。
  void _apply() {
    final DisplayModeFfi? ffi = _ffi;
    if (ffi == null) {
      return;
    }
    final int rate = _foreground ? _selected : 0;
    // 原生侧续约失败会置位 needsRestart：此时连接已经断了，必须重建一次，
    // 否则去重会让后续所有 apply 都被跳过，表现为"设了再也不生效"。
    if (_applied == rate && ffi.needsRestart()) {
      _applied = -1;
    }
    if (rate == _applied) {
      return;
    }
    final int result = ffi.setRate(rate);
    // 失败时不保留 applied，否则下一次去重会把重试吞掉。
    _applied = result == 0 ? rate : 0;
    if (result != 0) {
      debugPrint('OhosDisplayMode: setRate($rate) failed: $result');
    }
  }

  /// 探测设备真正支持的档位。首次调用会扰动面板约 N×180ms，之后走缓存。
  Future<List<int>> _probeSupported() async {
    final List<int>? cached = _supportedCache;
    if (cached != null) {
      return cached;
    }
    final DisplayModeFfi? ffi = _ffi;
    if (ffi == null) {
      _supportedCache = const <int>[];
      return _supportedCache!;
    }
    if (ffi.capability() & kCapabilityRateRange == 0) {
      // API < 20：无法请求档位，只能报告当前值。
      final int current = ffi.refreshRate();
      _supportedCache = current > 0 ? <int>[current] : const <int>[];
      return _supportedCache!;
    }

    // 记录探测前的状态，结束后原样恢复。
    final int previousSelected = _selected;
    final int baseline = _measureNow(ffi);

    final List<int> found = <int>[];
    try {
      for (final int rate in _candidateRates) {
        final int result = ffi.setRate(rate);
        if (result != 0) {
          continue;
        }
        final int measured = await _measure(ffi);
        if ((measured - rate).abs() <= _tolerance && !found.contains(measured)) {
          found.add(measured);
        }
      }
    } finally {
      // 无论探测中途是否抛错，都必须把请求撤掉，否则面板会被留在某个探测档位上。
      ffi.setRate(0);
      _selected = previousSelected;
      _applied = -1;
    }

    // 探测不出任何档位时（例如系统一律拒绝请求）至少保留真实当前值。
    if (found.isEmpty && baseline > 0) {
      found.add(baseline);
    }
    found.sort();

    _supportedCache = List<int>.unmodifiable(found);
    // 恢复用户原本的选择；若它已不在新集合里，退回跟随系统。
    if (_selected != 0 && !found.contains(_selected)) {
      _selected = 0;
    }
    _apply();
    return _supportedCache!;
  }

  Future<int> _measure(DisplayModeFfi ffi) async {
    await Future<void>.delayed(_sampleDelay);
    return _measureNow(ffi);
  }

  int _measureNow(DisplayModeFfi ffi) {
    final int ns = ffi.periodNs();
    if (ns > 0) {
      return (1000000000 / ns).round();
    }
    final int reported = ffi.refreshRate();
    return reported;
  }

  int _closestId(List<int> rates, int target) {
    if (rates.isEmpty) {
      return 0;
    }
    int bestId = 1;
    int bestDelta = (rates[0] - target).abs();
    for (int index = 1; index < rates.length; index++) {
      final int delta = (rates[index] - target).abs();
      if (delta < bestDelta) {
        bestDelta = delta;
        bestId = index + 1;
      }
    }
    return bestId;
  }
}

class _OhosLifecycleObserver with WidgetsBindingObserver {
  _OhosLifecycleObserver(this._onChanged);

  final void Function(AppLifecycleState state) _onChanged;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _onChanged(state);
  }
}

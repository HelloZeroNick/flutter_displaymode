## 0.7.1

* HarmonyOS support (no ArkTS/NAPI layer).
  * Refresh-rate requests go through `ohos/src/main/cpp/display_mode.c`, which keeps an
    `OH_NativeVSync` connection alive and re-arms it inside the vsync callback — the only
    part Dart cannot do, because the system drops the panel back to 60 Hz when there is no
    touch input and a single request does not persist.
  * All policy lives in Dart (`lib/src/ohos/`): capability detection, rate probing,
    de-duplication, app lifecycle handling.
  * HarmonyOS has no "enumerate supported refresh rates" API in the NDK, so `supported`
    is produced by probing candidate rates and reading back the real vsync period.
    Results are cached; the first call briefly perturbs the panel.
  * `setPreferredMode` maps to "request this rate", since HarmonyOS has no display-mode
    switch. Check `active` to see what the system actually granted.

## 0.7.0

* Android project upgrades

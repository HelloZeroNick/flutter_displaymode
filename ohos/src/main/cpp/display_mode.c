/*
 * flutter_displaymode — HarmonyOS 原生半身。
 *
 * 本文件只做一件 Dart 做不到的事：维持一条 OH_NativeVSync 连接，并在**每一帧的
 * native 回调里**重新 RequestFrame，把期望刷新率档位持续投给系统。
 *
 * 为什么自循环必须在 native：
 *   系统在无触摸时会把面板降回 60Hz，所以"设一次"不会常驻，必须逐帧续约。若把这个
 *   重投动作交给 Dart（每帧一次 isolate 往返），120Hz 下每秒 120 次；Flutter 主
 *   isolate 恰恰是高刷时最忙的那个，漏一次连接就断，面板掉回 60Hz 且不会自愈。
 *
 * 本文件刻意不承载任何业务逻辑：档位探测、去重、前后台、supported/active/preferred
 * 语义全部在 Dart 侧（lib/src/ohos/）。这里只暴露几个标量读写函数，Dart 通过
 * dart:ffi 直接调用，不需要任何 ArkTS/NAPI 桥。
 *
 * 兼容性：OH_NativeVSync_SetExpectedFrameRateRange 是 API 20 新增，用 dlsym 解析，
 * 低版本设备上退化为"无此能力"而不是整库加载失败，由 Dart 侧如实反映。
 */

#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>

#include <hilog/log.h>
#include <native_vsync/native_vsync.h>
#include <window_manager/oh_display_info.h>
#include <window_manager/oh_display_manager.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0xD15B
#define LOG_TAG "DisplayMode"

#define FFI_PLUGIN_EXPORT __attribute__((visibility("default")))

/* 能力位。Dart 侧据此决定是走"真请求"还是"降级为只读当前值"。 */
#define FDHR_CAP_RATE_RANGE 0x1
#define FDHR_CAP_PERIOD 0x2

/* 允许请求的档位区间。真实可用档位由 Dart 侧探测后收窄。 */
#define FDHR_RATE_MIN 30
#define FDHR_RATE_MAX 240

typedef int (*SetRangeFn)(OH_NativeVSync *, OH_NativeVSync_ExpectedRateRange *);

static pthread_once_t g_load_once = PTHREAD_ONCE_INIT;
static SetRangeFn g_set_range = NULL;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static OH_NativeVSync *g_vsync = NULL;
/* 会话号：Stop 之后已派发的回调靠它判定自己属于旧会话，绝不能把新会话 arm 起来。 */
static uintptr_t g_generation = 0;
static uint64_t g_frames = 0;
static int64_t g_period_ns = -1;
/* 续约失败后置位，供 Dart 侧下次 apply 时重建连接（否则自循环断了再也回不来）。 */
static int32_t g_restart_pending = 0;

static void LoadSymbolsOnce(void)
{
    /* 已由本库直接链接，RTLD_NOLOAD 只是取句柄；失败时退回普通 dlopen。 */
    void *handle = dlopen("libnative_vsync.so", RTLD_NOW | RTLD_NOLOAD);
    if (handle == NULL) {
        handle = dlopen("libnative_vsync.so", RTLD_NOW | RTLD_LOCAL);
    }
    if (handle == NULL) {
        OH_LOG_WARN(LOG_APP, "libnative_vsync.so not loadable, rate range unavailable");
        return;
    }
    g_set_range = (SetRangeFn)dlsym(handle, "OH_NativeVSync_SetExpectedFrameRateRange");
    if (g_set_range == NULL) {
        OH_LOG_WARN(LOG_APP, "SetExpectedFrameRateRange missing (API < 20)");
    }
}

static void EnsureSymbols(void)
{
    pthread_once(&g_load_once, LoadSymbolsOnce);
}

/* rate == 0 表示撤销请求。返回 0 成功。 */
static int32_t ApplyRateLocked(OH_NativeVSync *target, int32_t rate)
{
    if (g_set_range == NULL) {
        return -1;
    }
    OH_NativeVSync_ExpectedRateRange range = { rate, rate, rate };
    return g_set_range(target, &range);
}

static void OnFrame(long long timestamp, void *token)
{
    (void)timestamp;
    pthread_mutex_lock(&g_lock);
    if (g_vsync == NULL || (uintptr_t)token != g_generation) {
        /* Stop 之前已经派发的回调：直接丢弃，不续约。 */
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_frames++;
    if (g_frames == 1) {
        long long period = -1;
        if (OH_NativeVSync_GetPeriod(g_vsync, &period) == 0 && period > 0) {
            g_period_ns = period;
        }
        OH_LOG_INFO(LOG_APP, "first callback, period=%{public}lld ns", (long long)g_period_ns);
    }
    if (OH_NativeVSync_RequestFrame(g_vsync, OnFrame, token) != 0) {
        /* 续约失败：先把档位请求撤掉，避免面板被一条死连接挂在目标档位上。 */
        (void)ApplyRateLocked(g_vsync, 0);
        g_restart_pending = 1;
        OH_LOG_ERROR(LOG_APP, "rearm failed, request released");
    }
    pthread_mutex_unlock(&g_lock);
}

static void Stop(void)
{
    OH_NativeVSync *old = NULL;
    pthread_mutex_lock(&g_lock);
    g_generation++;
    old = g_vsync;
    g_vsync = NULL;
    g_restart_pending = 0;
    if (old != NULL) {
        (void)ApplyRateLocked(old, 0);
        OH_LOG_INFO(LOG_APP, "stopped, callbacks=%{public}llu", (unsigned long long)g_frames);
    }
    pthread_mutex_unlock(&g_lock);
    /* 锁外销毁：可能还有回调正等着这把锁。 */
    if (old != NULL) {
        OH_NativeVSync_Destroy(old);
    }
}

/**
 * 设置期望档位。rate == 0 撤销请求。
 * 返回 0 成功；-1 表示为参数越界或系统不支持该能力；非 0 为 NativeVSync 错误码。
 */
FFI_PLUGIN_EXPORT int32_t fdhr_set_rate(int32_t rate)
{
    if (rate != 0 && (rate < FDHR_RATE_MIN || rate > FDHR_RATE_MAX)) {
        return -1;
    }
    EnsureSymbols();
    Stop();
    if (rate == 0) {
        return 0;
    }
    if (g_set_range == NULL) {
        return -1;
    }
    int32_t result = 0;
    pthread_mutex_lock(&g_lock);
    static const char kName[] = "flutter_displaymode";
    g_vsync = OH_NativeVSync_Create(kName, (unsigned int)(sizeof(kName) - 1));
    if (g_vsync == NULL) {
        result = -1;
    } else {
        g_frames = 0;
        g_period_ns = -1;
        result = ApplyRateLocked(g_vsync, rate);
        if (result == 0) {
            result = OH_NativeVSync_RequestFrame(g_vsync, OnFrame, (void *)g_generation);
        }
    }
    pthread_mutex_unlock(&g_lock);
    OH_LOG_INFO(LOG_APP, "set_rate request=%{public}d Hz result=%{public}d", rate, result);
    if (result != 0) {
        Stop();
    }
    return result;
}

/**
 * 当前 vsync 周期（ns）；无连接或读取失败返回 -1。
 *
 * 必须**实时**向系统取，不能返回首帧缓存值：面板切换档位要花若干帧，
 * 首帧读到的往往还是旧档位（例如刚请求 120 却仍报 60 的 16666666ns）。
 * 本函数只在探测/查询时被调用（每次设置几十次），不在逐帧路径上。
 */
FFI_PLUGIN_EXPORT int64_t fdhr_period_ns(void)
{
    int64_t value = -1;
    pthread_mutex_lock(&g_lock);
    if (g_vsync != NULL) {
        long long period = -1;
        if (OH_NativeVSync_GetPeriod(g_vsync, &period) == 0 && period > 0) {
            g_period_ns = period;
            value = (int64_t)period;
        }
    }
    pthread_mutex_unlock(&g_lock);
    return value;
}

/** 能力位：bit0 = 可请求档位（API >= 20），bit1 = 可读回周期。 */
FFI_PLUGIN_EXPORT int32_t fdhr_capability(void)
{
    EnsureSymbols();
    int32_t caps = 0;
    if (g_set_range != NULL) {
        caps |= FDHR_CAP_RATE_RANGE;
    }
    caps |= FDHR_CAP_PERIOD;
    return caps;
}

/** 上一次续约是否失败（失败时 Dart 侧应重建连接）。 */
FFI_PLUGIN_EXPORT int32_t fdhr_needs_restart(void)
{
    int32_t value;
    pthread_mutex_lock(&g_lock);
    value = g_restart_pending;
    pthread_mutex_unlock(&g_lock);
    return value;
}

/** 累计回调次数，仅用于诊断。 */
FFI_PLUGIN_EXPORT uint64_t fdhr_callbacks(void)
{
    uint64_t value;
    pthread_mutex_lock(&g_lock);
    value = g_frames;
    pthread_mutex_unlock(&g_lock);
    return value;
}

/* 以下三个直接转发系统显示服务，省掉 Dart 侧的 out 参数分配。 */

/** 当前面板刷新率（Hz）；失败返回 -1。 */
FFI_PLUGIN_EXPORT int32_t fdhr_refresh_rate(void)
{
    uint32_t rate = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayRefreshRate(&rate) != DISPLAY_MANAGER_OK) {
        return -1;
    }
    return (int32_t)rate;
}

FFI_PLUGIN_EXPORT int32_t fdhr_display_width(void)
{
    int32_t width = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayWidth(&width) != DISPLAY_MANAGER_OK) {
        return -1;
    }
    return width;
}

FFI_PLUGIN_EXPORT int32_t fdhr_display_height(void)
{
    int32_t height = 0;
    if (OH_NativeDisplayManager_GetDefaultDisplayHeight(&height) != DISPLAY_MANAGER_OK) {
        return -1;
    }
    return height;
}

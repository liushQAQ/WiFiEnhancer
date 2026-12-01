#pragma once

#import <Foundation/Foundation.h>

#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#import <roothide.h>
#else
#import <rootless.h>
#endif

static inline NSString *wifienhancer_resourcePath(NSString *rootfsPath) {
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(rootfsPath);
#else
    return ROOT_PATH_NS_VAR(rootfsPath);
#endif
}

static inline NSString *wifienhancer_preferencesPath(void) {
    NSString *path = @"/var/mobile/Library/Preferences/com.liush.wifienhancer.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    // Mobile user preferences do not use the rootless installation prefix.
    return path;
#endif
}

// SpringBoard 侧把扫描详情写到手机用户可读的缓存目录，设置面板（Preferences 进程）直接读。
// 面板进程拿不到 wlan entitlement，所以不能自己扫描，只能读这份快照。
static inline NSString *wifienhancer_snapshotPath(void) {
    NSString *path = @"/var/mobile/Library/Caches/com.liush.wifienhancer/snapshot.json";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// v2.7.2：轻量「当前已连接 WiFi」缓存。引擎每拍(5s)现场读 SSID 后即写，
// 二维码面板入口读它 —— 不受「信号好不扫描 → snapshot.json 不刷新」影响，
// 切网后一拍内即可拿到真实 SSID。与快照同目录，真实用户路径不加越狱前缀。
static inline NSString *wifienhancer_currentWiFiPath(void) {
    NSString *path = @"/var/mobile/Library/Caches/com.liush.wifienhancer/current_wifi.json";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// v5.4.0：进程外执行工具。二进制装在 jailbreak 安装前缀下（rootless=/var/jb），
// 引擎经 posix_spawn 拉起；结果文件与快照同目录（真实用户目录，两端不加前缀）。
static inline NSString *wifienhancer_helperBinaryPath(void) {
    return wifienhancer_resourcePath(@"/usr/bin/wifienhancer");
}

static inline NSString *wifienhancer_helperResultPath(void) {
    NSString *path = @"/var/mobile/Library/Caches/com.liush.wifienhancer/helper_result.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

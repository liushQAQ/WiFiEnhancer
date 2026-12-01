#pragma once

#import <Foundation/Foundation.h>

// 面板是 .mm（Objective-C++），这两个 C 函数若不加 extern "C"，
// 声明会按 C++ 规则修饰符号名，链接时找不到实现（v2.1.0 首次构建实测）。
#ifdef __cplusplus
extern "C" {
#endif

// 崩溃日志采集器：进程内直接读 /var/mobile/Library/Logs/CrashReporter。
// SpringBoard 与 Preferences 两个进程都会链接本文件；沙盒读不到时由对方兜底
// （面板发通知让 SpringBoard 抓，写盘到 crashReportOutputPath 后面板再读）。

static inline NSString *wifienhancer_crashReportOutputPath(void) {
    return @"/var/mobile/Library/Caches/com.liush.wifienhancer/crash_report.txt";
}

// 崩溃日志目录（Filza 直开用）。
static inline NSString *WiFiEnhancerCrashDirPath(void) {
    return @"/var/mobile/Library/Logs/CrashReporter";
}

// 崩溃文件清单（按修改时间倒序；key: path/name/mtime）。沙盒读不到返回空数组。
NSArray<NSDictionary *> *WiFiEnhancerCrashFileList(void);

// 返回汇总文本（v5.3.6：全量摘要 + 优先 SpringBoard/WiFiFW 相关一份全文）；无文件返回空串。
NSString *WiFiEnhancerCollectCrashReports(void);

#ifdef __cplusplus
}
#endif

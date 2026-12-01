#pragma once

#import <Foundation/Foundation.h>

@interface WiFiEnhancerEngine : NSObject
+ (instancetype)wifienhancer_shared;
- (void)wifienhancer_start;
- (void)wifienhancer_forceScan;      // 忽略间隔，立刻评估一次
- (void)wifienhancer_collectCrashReports;  // 抓 SpringBoard 崩溃日志写盘，供面板复制
- (void)wifienhancer_reloadTimer;    // 配置变更后由引擎自己节流，无需重建
@end

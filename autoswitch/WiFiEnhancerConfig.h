#pragma once

#import <Foundation/Foundation.h>

// 强制扫描通知：面板发 Darwin 通知，SpringBoard 内引擎立即执行一次扫描。
static NSString * const WiFiEnhancerForceScanNotification = @"com.liush.wifienhancer.force-scan";

@interface WiFiEnhancerConfig : NSObject
+ (instancetype)wifienhancer_shared;
- (BOOL)wifienhancer_isEnabled;
- (id)wifienhancer_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (NSInteger)wifienhancer_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue;
- (BOOL)wifienhancer_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue;
- (NSString *)wifienhancer_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue;
- (BOOL)wifienhancer_debugLog;
- (BOOL)wifienhancer_skipWhenLocked;
- (BOOL)wifienhancer_prefer5G;
- (NSArray<NSString *> *)wifienhancer_whitelist;
- (void)wifienhancer_reload;
@end

#pragma once

#import <Foundation/Foundation.h>

// 仅落盘到 /var/mobile/Library/Logs，便于面板读取与真机排障。
@interface WiFiEnhancerLog : NSObject
+ (NSString *)wifienhancer_path;
+ (void)wifienhancer_log:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
+ (void)wifienhancer_verbose:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);
+ (NSString *)wifienhancer_tailWithLines:(NSInteger)lines;
+ (void)wifienhancer_clear;
@end

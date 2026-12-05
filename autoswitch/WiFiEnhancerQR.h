#pragma once

#import <UIKit/UIKit.h>

// WiFi 二维码分享（iOS 相机/扫码器可直连）
// 内容按通用规范：WIFI:T:WPA;S:<SSID>;P:<密码>;H:false;;
// tweak 与面板共用这一份实现，避免两边各写一套。
@interface WiFiEnhancerQR : NSObject

// 读「当前已连接 WiFi」的 ssid / password / securityMode。
// 全程 dlsym + 判空：Preferences 与 SpringBoard 两个进程都能安全调用，拿不到就返回 nil。
// 返回 @{ @"ssid":NSString, @"password":NSString(可空), @"security":NSNumber }
+ (NSDictionary *)wifienhancer_currentWiFiInfo;

// v2.7.5：同上，但把 spawn helper 的等待放到后台队列，回调回主线程。
+ (void)wifienhancer_currentWiFiInfoAsync:(void (^)(NSDictionary *info))completion;

// 按指定 SSID 从密码缓存取密码（WiFi 页现场拿到的实时 SSID 用它查）。
// 只读磁盘缓存，不碰 MobileWiFi，Preferences 进程安全。
+ (NSString *)wifienhancer_passwordForSSID:(NSString *)ssid;

// 拼扫码串：securityMode 用 kCWSecurity* 枚举（与 hook 里同一套值）
+ (NSString *)wifienhancer_payloadForSSID:(NSString *)ssid
                                 password:(NSString *)password
                             securityMode:(NSInteger)securityMode;

// 渲染黑白二维码（白底、无插值放大，扫得动）
+ (UIImage *)wifienhancer_imageForPayload:(NSString *)payload size:(CGFloat)size;

// 弹窗展示：密码为空时给出提示而不是生成扫不动的码
+ (void)wifienhancer_presentForSSID:(NSString *)ssid
                           password:(NSString *)password
                       securityMode:(NSInteger)securityMode
                               host:(UIViewController *)host;

@end

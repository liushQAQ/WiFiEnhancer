#pragma once

#import <UIKit/UIKit.h>

// WiFi 二维码分享（iOS 相机/扫码器可直连）
// 内容按通用规范：WIFI:T:WPA;S:<SSID>;P:<密码>;H:false;;
// tweak 与面板共用这一份实现，避免两边各写一套。
@interface WiFiEnhancerQR : NSObject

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

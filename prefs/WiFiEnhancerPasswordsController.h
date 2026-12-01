#pragma once

#import <UIKit/UIKit.h>
#import <Preferences/PSViewController.h>

// 已存网络密码列表页（v2.6.0 根治方案）。
// 系统「已知网络」页在 iOS 16 多巴胺上 hook 会闪退，本插件不再碰它；
// 已存网络密码改在这个自己的页面里显示，数据来自 helper dump 的磁盘缓存，
// Preferences 进程全程只读文件、绝不调 MobileWiFi，永不崩。
//
// 必须继承 PSViewController，否则 Preferences 一 push 就 unrecognized selector 闪退。
@interface WiFiEnhancerPasswordsController : PSViewController <UITableViewDataSource, UITableViewDelegate>
@end

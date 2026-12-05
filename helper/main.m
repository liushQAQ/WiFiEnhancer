// LiushWiFiHelper —— WiFi 择优切换 v5.4.0 的进程外执行工具。
//
// 背景（交接卡「核心问题」）：SpringBoard 进程内直接调 MobileWiFi 的关联，
// 过渡期一翻动就 respring，三次实证、进程内加固十几版无效——这是 iOS 16 上
// 这条路的本病。v5.4.0 按老总拍板把「执行连接」移出 SpringBoard：
// 决策（何时切/切到哪）留在引擎，执行（扫描+关联）由本独立 root 进程完成。
//
// 架构参照 wifiutil（qpiu/wifiutil，MIT，十年生产验证）：
//   独立进程 + com.apple.wifi.manager-access entitlement + 直接链接 MobileWiFi。
//
// 用法：
//   wifienhancer join <ssid> [bssid]
// 行为：扫描 → 按 SSID 找网络（指定 BSSID 时先精确匹配同名 AP，找不到退回
//       已存网络列表，自带凭据）→ 关联 → 把业务结果写入结果文件 →
//       以退出码 0（成功）/ 非 0（失败）退出。
// 超时全部内置（扫描 15s / 关联 30s），父进程（引擎）另有 35s waitpid 兜底。

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <string.h>
#import <dlfcn.h>
#import <unistd.h>   // getpid / usleep
#import <stdio.h>    // remove（v2.7.5 删除旧位置的明文密码副本）
#import <sys/stat.h>  // chmod（v2.7.5 收紧密码缓存权限）
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#import <roothide.h>
#endif

// ---- MobileWiFi 私有符号直接声明（链接 theos SDK 的 MobileWiFi.tbd）----
// 签名以本机实证为准，不照抄 wifiutil 老头文件：
//   * WiFiDeviceClientScanAsync      —— 4 参 C 函数指针形式（SpringBoard 内 tweak
//     以 dlsym 同形式扫描常年正常，与 wifiutil 一致）。
//   * WiFiDeviceClientAssociateAsync —— iOS 16 实证是三参 block 形式（tweak 以
//     dlsym 同形式三次切换成功）；wifiutil 头文件里的 5 参 C 回调是 iOS 7 时代
//     签名，已变，禁止照抄。
typedef void *__liush_manager_ref;
typedef void *__liush_device_ref;
typedef void *__liush_network_ref;

extern __liush_manager_ref WiFiManagerClientCreate(CFAllocatorRef allocator, uint32_t flags);
extern __liush_device_ref WiFiManagerClientGetDevice(__liush_manager_ref manager);
extern CFArrayRef WiFiManagerClientCopyDevices(__liush_manager_ref manager);
extern void WiFiManagerClientScheduleWithRunLoop(__liush_manager_ref manager,
                                                 CFRunLoopRef runLoop, CFStringRef mode);
extern CFArrayRef WiFiManagerClientCopyNetworks(__liush_manager_ref manager);
extern int WiFiDeviceClientScanAsync(__liush_device_ref device, CFDictionaryRef options,
                                     void (*callback)(__liush_device_ref, CFArrayRef,
                                                      CFErrorRef, void *),
                                     void *token);
extern void WiFiDeviceClientAssociateAsync(__liush_device_ref device,
                                           __liush_network_ref network,
                                           void (^callback)(int result));
extern CFStringRef WiFiNetworkGetSSID(__liush_network_ref network);
extern CFStringRef WiFiNetworkCopyPassword(__liush_network_ref network);  // v2.5.0：dump 已存网络密码用
// v5.4.3：WiFiNetworkGetBSSID 不在 theos SDK 的 MobileWiFi.tbd（同 CopyAvailableNetworks
// 先例，铁律 9 同源）——直链必炸 CI 链接，改 dlsym 运行时解析（引擎侧同配方）。
extern int WiFiNetworkGetRSSI(__liush_network_ref network);

// 前置声明（下方定义）：current 命令要复用 daemon 握手等待。
static void liush_helper_waitWifiDaemon(void);

// v2.7.3：现场读当前连接 WiFi 的私有符号（dlsym，缺失不炸链接）。
// 二维码入口点击时 spawn 一次本 helper 的 `current` 命令，现场读 SSID 写缓存，
// 实现「点一次刷一次」，不再依赖引擎心跳/扫描快照。
typedef __liush_network_ref (*LiushCopyCurrentNetworkFn)(__liush_device_ref);

// 当前 WiFi 缓存路径（与 tweak 侧 WiFiEnhancerPaths.h / QR.m 完全一致）。
static NSString *liush_helper_currentWiFiPath(void) {
    NSString *path = @"/var/mobile/Library/Caches/com.liush.wifienhancer/current_wifi.json";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// current 命令：现场读当前已连接网络 SSID，写进 current_wifi.json。
// 全程判空 + 不手动 CFRelease，失败就不写（保留上一次成功的值，不误清）。
static int liush_helper_readCurrent(void) {
    @autoreleasepool {
        NSString *ssid = nil;
        liush_helper_waitWifiDaemon();  // 等 XPC 握手，避开 SIGBUS 窗口
        @try {
            __liush_manager_ref manager = WiFiManagerClientCreate(kCFAllocatorDefault, 0);
            if (manager) {
                LiushCopyCurrentNetworkFn copyCurrent =
                    (LiushCopyCurrentNetworkFn)dlsym(RTLD_DEFAULT, "WiFiDeviceClientCopyCurrentNetwork");
                // 用 CopyDevices 拿设备（不碰 GetDevice 悬挂单例，与 join 同配方）
                CFArrayRef devices = WiFiManagerClientCopyDevices(manager);
                if (devices && CFArrayGetCount(devices) > 0 && copyCurrent) {
                    __liush_device_ref device = (__liush_device_ref)CFArrayGetValueAtIndex(devices, 0);
                    __liush_network_ref net = copyCurrent(device);
                    if (net) {
                        CFStringRef name = WiFiNetworkGetSSID(net);
                        if (name && CFGetTypeID(name) == CFStringGetTypeID() && CFStringGetLength(name) > 0) {
                            ssid = (__bridge NSString *)name;
                        }
                    }
                }
                if (devices) CFRelease(devices);
            }
        } @catch (NSException *e) {
        }
        @try {
            if (!ssid.length) {
                id mgr = [NSClassFromString(@"SBWiFiManager") performSelector:@selector(sharedInstance)];
                id name = [mgr respondsToSelector:@selector(currentNetworkName)]
                    ? [mgr performSelector:@selector(currentNetworkName)] : nil;
                if ([name isKindOfClass:[NSString class]] && [name length]) ssid = name;
            }
        } @catch (NSException *e) {
        }
        if (ssid.length) {
            NSDictionary *cw = @{ @"ssid": ssid };
            NSData *data = [NSJSONSerialization dataWithJSONObject:cw options:0 error:NULL];
            NSString *path = liush_helper_currentWiFiPath();
            [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                      withIntermediateDirectories:YES attributes:nil error:NULL];
            [data writeToFile:path options:NSDataWritingAtomic error:NULL];
            return 0;
        }
        return 1;  // 没读到就不写，保留上次缓存，绝不误清成旧/空值
    }
}

// ---- 结果文件 ----
// 与 SpringBoard 侧约定：/var/mobile 是真实用户目录，rootless/roothide 都不加安装前缀。
// roothide 映射与 Paths.h（tweak 侧）保持同一套 #ifdef，两端永远写同一个文件。
static NSString *liush_helper_resultPath(void) {
    NSString *path = @"/var/mobile/Library/Caches/com.liush.wifienhancer/helper_result.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// 业务结果码（写进结果文件，供引擎与日志判读）：
//   0  = 关联成功
//   10 = WiFiManagerClientCreate 返回 NULL（缺 manager-access entitlement）
//   11 = 拿不到 WiFi 设备
//   12 = 扫描回调超时未到达
//   13 = 扫描结果与已存网络都找不到目标 SSID
//   14 = 关联回调超时未到达
//   20 = 用法错误；21 = SSID 为空；其他 = 系统关联回传的错误码原样透传
static void liush_helper_writeResult(int code, NSString *ssid, NSString *detail) {
    @autoreleasepool {
        NSString *path = liush_helper_resultPath();
        [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        NSDictionary *result = @{
            @"code": @(code),
            @"ssid": ssid ?: @"",
            @"detail": detail ?: @"",
            @"timestamp": @([[NSDate date] timeIntervalSince1970]),
        };
        [result writeToFile:path atomically:YES];
    }
}

// v2.5.0：分阶段留痕。每过一关就写一次 stage，进程若被 SIGBUS 直接打死，
// 结果文件停在最后写到的 stage，引擎/日志就能精确定位崩在哪一步——
// 不再只有「无结果文件」这种啥也说明不了的死法。
// stage 用单独文件写（不污染业务结果文件），attomic 保证不写坏。
static void liush_helper_stage(NSString *stage, NSString *ssid) {
    @autoreleasepool {
        NSString *dir = @"/var/mobile/Library/Caches/com.liush.wifienhancer";
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *path = [dir stringByAppendingPathComponent:@"helper_stage.plist"];
        NSDictionary *d = @{
            @"stage": stage ?: @"",
            @"ssid": ssid ?: @"",
            @"pid": @(getpid()),
            @"timestamp": @([[NSDate date] timeIntervalSince1970]),
        };
        [d writeToFile:path atomically:YES];
    }
}

// v2.5.0：XPC 握手等待。iOS 16 上 manager/device 的内部单例字典在 XPC 握手
// 未完成时是悬挂的，一碰就 SIGBUS（信号级，@try 抓不住）。给 daemon 一段
// 就绪时间再碰 MobileWiFi。这不是「赌运气」——下面每一步都有 stage 留痕，
// 引擎侧还有多次重试兜底，三重叠加把竞态窗口压到最低。
static void liush_helper_waitWifiDaemon(void) {
    usleep(700 * 1000);  // 700ms，实测够 daemon 完成握手；过长会拖慢切换
}

// v2.5.0：已存网络密码缓存文件。helper 有 entitlement，能读密码；
// Preferences 进程没 entitlement，碰 MobileWiFi 就 SIGBUS。所以由 helper
// 把「SSID → 密码」dump 到这个文件，已知网络页/二维码只读文件，彻底不碰 MobileWiFi。
static NSString *liush_helper_knownPasswordsPath(void) {
    // v2.7.5：Caches 会被系统清空（表现为密码页空/二维码没密码），改放 Application Support。
    NSString *path = @"/var/mobile/Library/Application Support/com.liush.wifienhancer/known_passwords.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// dump 命令：把所有已存网络的 SSID → 密码写进缓存文件。
// 全程判空 + 不手动 CFRelease（CopyPassword 在部分 iOS 是 +0，手动释放会崩）。
static int liush_helper_dumpKnownPasswords(void) {
    @autoreleasepool {
        liush_helper_waitWifiDaemon();
        __liush_manager_ref manager = WiFiManagerClientCreate(kCFAllocatorDefault, 0);
        if (!manager) {
            liush_helper_writeResult(10, nil, @"dump: manager 返回 NULL");
            return 1;
        }
        CFArrayRef known = WiFiManagerClientCopyNetworks(manager);
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        if (known) {
            for (CFIndex i = 0; i < CFArrayGetCount(known); i++) {
                __liush_network_ref net = (__liush_network_ref)CFArrayGetValueAtIndex(known, i);
                CFStringRef name = WiFiNetworkGetSSID(net);
                if (!name || CFGetTypeID(name) != CFStringGetTypeID() || CFStringGetLength(name) == 0) continue;
                NSString *ssid = (__bridge NSString *)name;
                CFStringRef pass = WiFiNetworkCopyPassword(net);
                NSString *pwd = @"";
                if (pass && CFGetTypeID(pass) == CFStringGetTypeID()) {
                    pwd = (__bridge NSString *)pass;  // 不释放：Get/Copy 语义不明，宁可泄漏不崩
                }
                out[ssid] = pwd;
            }
            CFRelease(known);  // Copy 规则：数组归我们释放，元素借用在循环内已用完
        }
        NSString *path = liush_helper_knownPasswordsPath();
        NSString *dir = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        [out writeToFile:path atomically:YES];
        // v2.7.5：属主归 mobile、目录 0700、文件 0600。
        // 原来 0755/0644，越狱机上任何 mobile 进程都能直接读走全部 WiFi 密码。
        chown([dir fileSystemRepresentation], 501, 501);
        chmod([dir fileSystemRepresentation], 0700);
        chown([path fileSystemRepresentation], 501, 501);
        chmod([path fileSystemRepresentation], 0600);
        // 旧位置的明文副本直接删掉，不留第二份
        remove([@"/var/mobile/Library/Caches/com.liush.wifienhancer/known_passwords.plist" fileSystemRepresentation]);
        liush_helper_writeResult(0, nil, [NSString stringWithFormat:@"dump: %lu 个网络", (unsigned long)out.count]);
        return 0;
    }
}

// ---- 扫描回调状态（回调经调度的 runloop 在主线程投递，与轮询同线程，无锁）----
static int g_scanDone = 0;
static NSArray *g_scanLive = nil;  // 回调结果的引用拷贝（借用+拷贝，绝不碰回调数组生命周期）

static void liush_helper_scanCallback(__liush_device_ref device, CFArrayRef results,
                                      CFErrorRef error, void *token) {
    // 铁律（交接卡 5.3.3 血案）：私有 CF 回调一律借用+拷贝，禁止 CFBridgingRelease。
    NSMutableArray *live = [NSMutableArray array];
    if (results) {
        NSArray *bridged = (__bridge NSArray *)results;
        if ([bridged isKindOfClass:[NSArray class]]) [live addObjectsFromArray:bridged];
    }
    g_scanLive = live;
    g_scanDone = 1;
}

// 在扫描结果数组里找目标网络；命中则 CFRetain 出来独享（关联期间系统持续持有指针，
// 对象绝不能在关联完成前被释放——v5.3.9 保活结论：无效于崩溃但对生命周期正确）。
// v5.4.3：wantBSSID 非空时两轮匹配——先 SSID+BSSID 精确（同名兜底指定 AP），
// 精确不中再退回仅按 SSID（等价系统自选）。借用规则同引擎侧（Get 系返回值不释放）。
static CFStringRef (*liush_helper_getBSSID)(__liush_network_ref) = NULL;  // dlsym 解析

static __liush_network_ref liush_helper_findNetwork(NSArray *list, CFStringRef want,
                                                    NSString *wantBSSID, NSInteger *outRSSI) {
    for (int pass = 0; pass < 2; pass++) {
        BOOL matchBSSID = (pass == 0) && wantBSSID.length > 0;
        if (pass == 0 && (wantBSSID.length == 0 || !liush_helper_getBSSID)) continue;  // 未指定或符号缺失：只走第二轮
        for (id item in list) {
            __liush_network_ref network = (__bridge __liush_network_ref)item;
            CFStringRef name = WiFiNetworkGetSSID(network);
            if (!name || CFGetTypeID(name) != CFStringGetTypeID()) continue;
            if (CFStringCompare(name, want, 0) != 0) continue;
            if (matchBSSID) {
                CFStringRef raw = liush_helper_getBSSID(network);
                if (!raw || CFGetTypeID(raw) != CFStringGetTypeID()) continue;
                NSString *bssid = (__bridge NSString *)raw;
                if ([bssid caseInsensitiveCompare:wantBSSID] != NSOrderedSame) continue;
            }
            CFRetain(network);
            if (outRSSI) *outRSSI = WiFiNetworkGetRSSI(network);
            return network;
        }
    }
    return NULL;
}

// runloop 轮询：0.5s 一拍，回调只置标志（不碰 runloop——回调若不在调度线程执行，
// 在回调里 Stop 会停错对象）。截止时间到了就放弃，绝不无限等待。
static void liush_helper_waitFlag(int *flag, NSTimeInterval timeoutSeconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSeconds];
    while (!*flag && [deadline timeIntervalSinceNow] > 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
    }
}

// v5.4.1 的 warmRunLoop 方案已废弃（.ips 225317/230030 证明固定预热是竞态赌运气，
// root 上下文也躲不过）。v5.4.2 改为 CopyDevices 轮询（见 main）。

int main(int argc, char **argv) {
    @autoreleasepool {
        liush_helper_getBSSID = (CFStringRef (*)(__liush_network_ref))
            dlsym(RTLD_DEFAULT, "WiFiNetworkGetBSSID");  // 缺失=NULL，findNetwork 自动降级
        // v2.7.3：current 命令——现场读当前 SSID 写缓存，二维码点击时点一次刷一次。
        if (argc >= 2 && strcmp(argv[1], "current") == 0) {
            return liush_helper_readCurrent();
        }
        // v2.5.0：dump 命令——把已存网络密码写缓存，供 Preferences/二维码只读。
        if (argc >= 2 && strcmp(argv[1], "dump") == 0) {
            return liush_helper_dumpKnownPasswords();
        }
        if (argc < 3 || strcmp(argv[1], "join") != 0) {
            liush_helper_writeResult(20, nil, @"用法: wifienhancer join <ssid> [bssid] | dump | current");
            return 2;
        }
        NSString *ssid = [NSString stringWithUTF8String:argv[2]];
        if (ssid.length == 0) {
            liush_helper_writeResult(21, nil, @"SSID 为空");
            return 2;
        }
        // v5.4.3：可选第 4 参 = 目标 BSSID（同名兜底指定 AP）；空串按未指定处理。
        NSString *wantBSSID = (argc >= 4) ? [NSString stringWithUTF8String:argv[3]] : nil;
        if (wantBSSID.length == 0) wantBSSID = nil;

        liush_helper_stage(@"01_start", ssid);
        liush_helper_waitWifiDaemon();          // v2.5.0：等 daemon 握手，避开 SIGBUS 窗口
        liush_helper_stage(@"02_daemon_ready", ssid);

        __liush_manager_ref manager = WiFiManagerClientCreate(kCFAllocatorDefault, 0);
        if (!manager) {
            // 返回 NULL = 缺 com.apple.wifi.manager-access（entitlement 没嵌入或无效）
            liush_helper_writeResult(10, ssid, @"WiFiManagerClientCreate 返回 NULL：缺 manager-access entitlement");
            return 1;
        }
        liush_helper_stage(@"03_manager_ok", ssid);
        // 回调走 runloop 投递，必须先把 manager 挂上主 runloop（与 tweak 侧同配方）。
        WiFiManagerClientScheduleWithRunLoop(manager, CFRunLoopGetMain(), kCFRunLoopCommonModes);

        // v5.4.2 根修（.ips 225317 root 也崩同栈 + 230030 崩点漂移实证）：
        // WiFiManagerClientGetDevice 读内部单例字典，XPC 握手未完成时字典悬挂，
        // 一碰就 SIGBUS——且是竞态（2.5s 预热有时够有时不够，225317 崩、230030
        // 同码却走通到关联）。wifiutil 十年生产配方 = 从不碰 GetDevice，只用
        // CopyDevices（Copy 语义：未就绪返回 NULL/空数组，可安全重试）。
        // 这里改成 0.5s 一拍轮询 CopyDevices，XPC 握手期间 runloop 持续转。
        __liush_device_ref device = NULL;
        NSDate *deviceDeadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
        while (!device && [deviceDeadline timeIntervalSinceNow] > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
            CFArrayRef devices = WiFiManagerClientCopyDevices(manager);
            if (devices) {
                if (CFArrayGetCount(devices) > 0) {
                    device = (__liush_device_ref)CFArrayGetValueAtIndex(devices, 0);
                    CFRetain(device);  // 关联期间系统持续持有指针，生命周期同 v5.3.9 铁律
                }
                CFRelease(devices);
            }
        }
        if (!device) {
            liush_helper_writeResult(11, ssid, @"CopyDevices 轮询 15s 拿不到 WiFi 设备");
            return 1;
        }
        liush_helper_stage(@"04_device_ok", ssid);

        // ---- 第一阶段：扫描（15s 截止）----
        g_scanDone = 0;
        g_scanLive = nil;
        WiFiDeviceClientScanAsync(device, (__bridge CFDictionaryRef)@{}, liush_helper_scanCallback, NULL);
        liush_helper_waitFlag(&g_scanDone, 15.0);
        if (!g_scanDone) {
            liush_helper_writeResult(12, ssid, @"扫描回调 15s 未到达");
            return 1;
        }
        liush_helper_stage(@"05_scanned", ssid);

        // ---- 第二阶段：定位目标网络（现场扫描优先 → 已存网络兜底）----
        CFStringRef want = CFStringCreateWithCString(kCFAllocatorDefault, argv[2], kCFStringEncodingUTF8);
        NSInteger targetRSSI = 0;
        NSString *source = @"";
        __liush_network_ref target = liush_helper_findNetwork(g_scanLive, want, wantBSSID, &targetRSSI);
        if (target) {
            source = wantBSSID ? @"现场扫描(指定BSSID)" : @"现场扫描";
        } else {
            // 兜底：已存网络列表自带凭据（不在现场结果里也允许尝试关联）。
            CFArrayRef known = WiFiManagerClientCopyNetworks(manager);
            if (known) {
                NSMutableArray *knownList = [NSMutableArray array];
                for (CFIndex i = 0; i < CFArrayGetCount(known); i++) {
                    [knownList addObject:(__bridge id)CFArrayGetValueAtIndex(known, i)];
                }
                CFRelease(known);  // Copy 规则归我们释放；元素已被 knownList 持有
                target = liush_helper_findNetwork(knownList, want, nil, &targetRSSI);
                if (target) source = @"已存网络";
            }
        }
        CFRelease(want);
        if (!target) {
            liush_helper_writeResult(13, ssid,
                wantBSSID ? @"扫描与已存网络都找不到该 SSID（含指定 BSSID）"
                          : @"扫描与已存网络都找不到该 SSID");
            return 1;
        }
        liush_helper_stage([NSString stringWithFormat:@"06_target_ok(%@)", source], ssid);

        // ---- 第三阶段：关联（30s 截止；三参 block 形式 = 本机实证签名）----
        // v2.5.0：关联失败重试。iOS 16 上首次 AssociateAsync 常因 XPC 竞态
        // 回 -999/-1 之类的临时错误，隔 1s 重试一次通常就成。最多 3 次。
        // __block 必须：block 捕获局部变量默认按值拷贝，不加 __block 回调的写入
        // 主循环永远看不见（等到 30s 超时，白切一次）。
        int assocCode = -1;
        BOOL assocDone = NO;
        for (int attempt = 1; attempt <= 3 && assocCode != 0; attempt++) {
            __block int cbCode = -1;
            __block int cbDone = 0;
            liush_helper_stage([NSString stringWithFormat:@"07_assoc_try%d", attempt], ssid);
            WiFiDeviceClientAssociateAsync(device, target, ^(int result) {
                cbCode = result;
                cbDone = 1;
            });
            liush_helper_waitFlag(&cbDone, 20.0);
            assocDone = (cbDone == 1);
            assocCode = assocDone ? cbCode : -1;
            if (assocCode == 0) break;
            // -999/负值 = XPC 竞态临时错误，值得重试；明确的正错误码（如密码错）
            // 重试也没用，但只重试 3 次成本可控，统一重试简化逻辑。
            if (attempt < 3) usleep(1000 * 1000);  // 1s 后再试
        }
        CFRelease(target);
        liush_helper_stage(@"08_assoc_done", ssid);
        if (!assocDone) {
            liush_helper_writeResult(14, ssid, @"关联回调 3 次均未到达");
            return 1;
        }

        liush_helper_writeResult(assocCode, ssid,
            [NSString stringWithFormat:@"%@ rssi=%ld%@ try=%d", source, (long)targetRSSI,
                wantBSSID ? [NSString stringWithFormat:@" bssid=%@", wantBSSID] : @"", 3]);
        return assocCode == 0 ? 0 : 1;
    }
}

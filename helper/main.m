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
// v5.4.3：WiFiNetworkGetBSSID 不在 theos SDK 的 MobileWiFi.tbd（同 CopyAvailableNetworks
// 先例，铁律 9 同源）——直链必炸 CI 链接，改 dlsym 运行时解析（引擎侧同配方）。
extern int WiFiNetworkGetRSSI(__liush_network_ref network);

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
        if (argc < 3 || strcmp(argv[1], "join") != 0) {
            liush_helper_writeResult(20, nil, @"用法: wifienhancer join <ssid> [bssid]");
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

        __liush_manager_ref manager = WiFiManagerClientCreate(kCFAllocatorDefault, 0);
        if (!manager) {
            // 返回 NULL = 缺 com.apple.wifi.manager-access（entitlement 没嵌入或无效）
            liush_helper_writeResult(10, ssid, @"WiFiManagerClientCreate 返回 NULL：缺 manager-access entitlement");
            return 1;
        }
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

        // ---- 第一阶段：扫描（15s 截止）----
        g_scanDone = 0;
        g_scanLive = nil;
        WiFiDeviceClientScanAsync(device, (__bridge CFDictionaryRef)@{}, liush_helper_scanCallback, NULL);
        liush_helper_waitFlag(&g_scanDone, 15.0);
        if (!g_scanDone) {
            liush_helper_writeResult(12, ssid, @"扫描回调 15s 未到达");
            return 1;
        }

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

        // ---- 第三阶段：关联（30s 截止；三参 block 形式 = 本机实证签名）----
        // __block 必须：block 捕获局部变量默认按值拷贝，不加 __block 回调的写入
        // 主循环永远看不见（等到 30s 超时，白切一次）。
        __block int assocCode = -1;
        __block int assocDone = 0;
        WiFiDeviceClientAssociateAsync(device, target, ^(int result) {
            assocCode = result;
            assocDone = 1;
        });
        liush_helper_waitFlag(&assocDone, 30.0);
        CFRelease(target);
        if (!assocDone) {
            liush_helper_writeResult(14, ssid, @"关联回调 30s 未到达");
            return 1;
        }

        liush_helper_writeResult(assocCode, ssid,
            [NSString stringWithFormat:@"%@ rssi=%ld%@", source, (long)targetRSSI,
                wantBSSID ? [NSString stringWithFormat:@" bssid=%@", wantBSSID] : @""]);
        return assocCode == 0 ? 0 : 1;
    }
}

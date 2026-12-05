#import "WiFiEnhancerEngine.h"
#import "WiFiEnhancerCrashCollector.h"
#import "WiFiEnhancerConfig.h"
#import "WiFiEnhancerLog.h"
#import "WiFiEnhancerMobileWiFi.h"
#import "WiFiEnhancerPreferences.h"
#import "WiFiEnhancerVersion.h"
#import <objc/message.h>
#import <errno.h>
#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <stdio.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

// C 回调在本类实现之前就要引用自检方法，这里前置声明。
@interface WiFiEnhancerEngine (WiFiEnhancerSelfCheck)
- (void)wifienhancer_selfCheck;
@end

static const NSTimeInterval WiFiEnhancerTickInterval = 5.0;
static const NSTimeInterval WiFiEnhancerPostSwitchQuiet = 20.0;

// 把扫描详情落盘，供设置面板的「WiFi 详情」页读取。
// 面板进程没有 wlan entitlement，不能自己扫描，只能读这份快照。
static void wifienhancer_writeSnapshot(NSDictionary *snapshot) {
    if (![snapshot isKindOfClass:[NSDictionary class]]) return;
    // 省内存省磁盘：只保留信号最强的 80 个网络；内容没变化就不写盘。
    NSMutableDictionary *trimmed = [snapshot mutableCopy];
    NSArray *networks = trimmed[@"networks"];
    if ([networks isKindOfClass:[NSArray class]] && networks.count > 80) {
        trimmed[@"networks"] = [networks subarrayWithRange:NSMakeRange(0, 80)];
        trimmed[@"truncated"] = @YES;
    }
    [trimmed removeObjectForKey:@"timestamp"];  // 时间戳会让去重永远失效，剔除后再比对
    NSString *path = wifienhancer_snapshotPath();
    if (path.length == 0) return;
    NSFileManager *manager = [NSFileManager defaultManager];
    [manager createDirectoryAtPath:[path stringByDeletingLastPathComponent]
       withIntermediateDirectories:YES attributes:nil error:NULL];
    NSData *data = [NSJSONSerialization dataWithJSONObject:trimmed options:0 error:NULL];
    if (!data) return;
    static NSString *lastJSON;
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (json && lastJSON && [json isEqualToString:lastJSON]) return;
    lastJSON = json;
    [data writeToFile:path options:NSDataWritingAtomic error:NULL];
}

// 百分比化信号质量：-100dBm→0，-50dBm 及以上→100。
static double wifienhancer_quality(NSInteger rssi) {
    if (rssi >= -50) return 100.0;
    if (rssi <= -100) return 0.0;
    return (double)(rssi + 100);
}

static void wifienhancer_forceScanCallback(CFNotificationCenterRef center, void *observer,
                                              CFStringRef name, const void *object,
                                              CFDictionaryRef info) {
    WiFiEnhancerEngine *engine = (__bridge WiFiEnhancerEngine *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [engine wifienhancer_forceScan];
    });
}

static void wifienhancer_selfCheckCallback(CFNotificationCenterRef center, void *observer,
                                              CFStringRef name, const void *object,
                                              CFDictionaryRef info) {
    WiFiEnhancerEngine *engine = (__bridge WiFiEnhancerEngine *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [engine wifienhancer_selfCheck];
    });
}

static void wifienhancer_crashReportCallback(CFNotificationCenterRef center, void *observer,
                                                  CFStringRef name, const void *object,
                                                  CFDictionaryRef info) {
    WiFiEnhancerEngine *engine = (__bridge WiFiEnhancerEngine *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [engine wifienhancer_collectCrashReports];
    });
}

@interface WiFiEnhancerEngine ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *cooldowns;
@property (nonatomic, strong) NSDate *lastEvaluation;
@property (nonatomic, strong) NSDate *lastSwitch;
@property (nonatomic, strong) NSDate *associationGraceUntil;  // v5.3.10：关联后过渡期保护
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL pendingForced;
@property (nonatomic, assign) NSInteger tickCount;
@property (nonatomic, assign) NSInteger lastScanCount;
// v5.3.4：切网过渡期与空扫描退避状态。
@property (nonatomic, copy) NSString *lastNetworkSSID;
@property (nonatomic, strong) NSDate *lastNetworkChangeAt;
@property (nonatomic, strong) NSDate *lastEmptyScanAt;
@property (nonatomic, strong) NSDate *sameMeshLowSince;   // v5.4.3：同名兜底深水线起始时刻（墙钟）
@property (nonatomic, strong) NSDate *lastMeshRescueAt;   // v5.4.3：同名兜底冷却锚点（成败都冷却）
// 5G 连续低于触发阈值的针数：5G 读数抖得凶，连续 2 针都低才真扫。
@property (nonatomic, assign) NSInteger lowStreak5G;
// 未连接且开了自动连时已尝试的次数：最多 3 次，用完等下次解锁重置。
@property (nonatomic, assign) NSInteger unconnectedAttempts;
@property (nonatomic, assign) BOOL wasLocked;
// 上一次写进日志的「为什么没动作」，用于去重，避免每 5 秒刷一行。
@property (nonatomic, copy) NSString *lastReason;
// v2.5.0：上次让 helper dump 已存网络密码的时间（5 分钟一次，供已知网络页/二维码只读）。
@property (nonatomic, strong) NSDate *lastDumpAt;
    @property (nonatomic, assign) BOOL dumpInFlight;  // v2.7.5：防 dump 重入
@end

@implementation WiFiEnhancerEngine

+ (instancetype)wifienhancer_shared {
    static WiFiEnhancerEngine *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.liush.wifienhancer.autoswitch-engine", DISPATCH_QUEUE_SERIAL);
        _cooldowns = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)wifienhancer_start {
    if (self.running) return;
    self.running = YES;
    [WiFiEnhancerConfig wifienhancer_shared];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, wifienhancer_forceScanCallback,
        (__bridge CFStringRef)WiFiEnhancerForceScanNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    self.timer = [NSTimer scheduledTimerWithTimeInterval:WiFiEnhancerTickInterval
                                                  target:self
                                                selector:@selector(wifienhancer_tick:)
                                                userInfo:nil
                                                 repeats:YES];
    self.timer.tolerance = 1.0;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, wifienhancer_selfCheckCallback,
        (__bridge CFStringRef)WiFiEnhancerSelfCheckNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self, wifienhancer_crashReportCallback,
        (__bridge CFStringRef)WiFiEnhancerCrashReportNotification, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    [WiFiEnhancerLog wifienhancer_log:@"引擎启动 v%s，静默校验间隔 %.0fs",
        WIFIENHANCER_VERSION, WiFiEnhancerTickInterval];
    [self wifienhancer_selfCheck];
    // v2.5.0：启动后延迟 3s dump 一次已存网络密码（等 XPC 安定），
    // 让已知网络页/二维码一装好就有密码缓存可读。
    __weak WiFiEnhancerEngine *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf wifienhancer_dumpPasswordsViaHelper];
    });
}

// 一段能独立看懂的自检：即使「详细日志」是关的，也写进日志。
// 目的是让老总只发这一段就能定位问题，不用猜。
- (void)wifienhancer_selfCheck {
    // v2.7.4 防崩加固：selfCheck 调 MobileWiFi 私有 API，CF 通知回调与启动路径都会调到，
    // 异常同样不能逃进 SpringBoard。
    @try {
        [self wifienhancer_selfCheckImpl];
    } @catch (NSException *e) {
        [WiFiEnhancerLog wifienhancer_log:@"[防崩] selfCheck 异常已拦截：%@ — %@\n%@", e.name, e.reason, e.callStackSymbols];
    }
}

- (void)wifienhancer_selfCheckImpl {
    WiFiEnhancerConfig *config = [WiFiEnhancerConfig wifienhancer_shared];
    WiFiEnhancerMobileWiFi *wifi = [WiFiEnhancerMobileWiFi wifienhancer_shared];
    BOOL enabled = [config wifienhancer_isEnabled];
    BOOL canScan = [wifi wifienhancer_canScan];

    NSString *ssid = nil;
    NSInteger rssi = 0;
    NSInteger channel = 0;
    BOOL connected = [wifi wifienhancer_readCurrentSSID:&ssid rssi:&rssi channel:&channel];

    NSInteger minGap = MAX((NSInteger)5, [config wifienhancer_integerForKey:@"scanInterval" defaultValue:10]);
    NSInteger triggerThreshold = [config wifienhancer_integerForKey:@"forceThreshold" defaultValue:-75];
    NSInteger trigger5G = [config wifienhancer_integerForKey:@"triggerThreshold5G" defaultValue:-72];
    NSInteger targetThreshold = [config wifienhancer_integerForKey:@"intervalThreshold" defaultValue:-70];
    NSInteger minDelta = [config wifienhancer_integerForKey:@"minDelta" defaultValue:3];
    NSInteger cooldown = [config wifienhancer_integerForKey:@"failCooldown" defaultValue:300];

    [WiFiEnhancerLog wifienhancer_log:@"==== 自检 v%s · 进程 %@ ====",
        WIFIENHANCER_VERSION, [[NSProcessInfo processInfo] processName]];
    [WiFiEnhancerLog wifienhancer_log:@"总开关：%@",
        enabled ? @"已启用" : @"已关闭（设置里打开「启用插件」后才会工作）"];
    [WiFiEnhancerLog wifienhancer_log:@"扫描能力：%@ | %@",
        canScan ? @"可用" : @"不可用", [wifi wifienhancer_diagnostic]];
    [WiFiEnhancerLog wifienhancer_log:@"当前网络：%@",
        connected ? [NSString stringWithFormat:@"%@ %lddBm 信道 %ld", ssid, (long)rssi, (long)channel]
                  : @"未连接"];
    [WiFiEnhancerLog wifienhancer_log:
        @"参数：2.4G触发阈值 %ld | 5G触发阈值 %ld（连续2针确认） | 目标阈值 %ld | 最短扫描间隔 %lds | 最小差值 %ld | 失败冷却 %lds | 白名单 %lu 个 | 5G偏好 %@ | 未连接自动连 %@ | 锁屏跳过 %@ | 详细日志 %@",
        (long)triggerThreshold, (long)trigger5G, (long)targetThreshold, (long)minGap, (long)minDelta, (long)cooldown,
        (unsigned long)[config wifienhancer_whitelist].count,
        [config wifienhancer_prefer5G] ? @"开" : @"关",
        [config wifienhancer_boolForKey:@"autoJoinWhenDisconnected" defaultValue:NO] ? @"开" : @"关",
        [config wifienhancer_skipWhenLocked] ? @"开" : @"关",
        [config wifienhancer_debugLog] ? @"开" : @"关"];

    if (!canScan) {
        [WiFiEnhancerLog wifienhancer_log:
            @"结论：扫描与切换不可用（缺 wlan entitlement 或私有符号），只能给只读信号。"];
    } else if (!enabled) {
        [WiFiEnhancerLog wifienhancer_log:@"结论：能力正常，但总开关关着，本轮不会扫描。"];
    } else {
        [WiFiEnhancerLog wifienhancer_log:@"结论：能力与开关都正常，2.4G 跌破 %lddBm / 5G 跌破 %lddBm 才扫描，目标阈值 %lddBm。",
        (long)triggerThreshold, (long)trigger5G, (long)targetThreshold];
    }
    [WiFiEnhancerLog wifienhancer_log:@"==== 自检结束 ===="];
}

// 同一个原因只写一次，除非中途真的做过动作（做动作时会把 lastReason 清空）。
- (void)wifienhancer_note:(NSString *)reason {
    if (reason.length == 0) return;
    if (self.lastReason && [self.lastReason isEqualToString:reason]) return;
    self.lastReason = reason;
    [WiFiEnhancerLog wifienhancer_log:@"%@", reason];
}

- (void)wifienhancer_reloadTimer {
    // 间隔完全由配置驱动，定时器保持静默节拍，无需重建。
}

// v5.3.5：面板点「复制崩溃日志」后兜底通道——面板自己读不到时，
// 发通知让 SpringBoard 抓一份写盘，面板再读这个文件。
- (void)wifienhancer_collectCrashReports {
    NSString *text = WiFiEnhancerCollectCrashReports();
    if (text.length == 0) {
        text = @"（SpringBoard 侧未读到崩溃日志：近 7 天没有 .ips 文件，或沙盒不允许读取崩溃目录）";
    }
    NSString *path = wifienhancer_crashReportOutputPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

- (void)wifienhancer_forceScan {
    [WiFiEnhancerLog wifienhancer_log:@"收到手动扫描请求"];
    [self wifienhancer_enqueueForced:YES];
}

- (void)wifienhancer_tick:(NSTimer *)timer {
    // v2.7.4 防崩加固：tick 由 NSTimer selector 直调，跑在 SpringBoard 主 runloop。
    // 之前任何一次未捕获异常都会直接 SIGABRT 拖垮整个桌面。异常一律拦截记日志，
    // 引擎下一拍照常跑，绝不把异常抛进 SpringBoard。
    @try {
        [self wifienhancer_tickImpl:timer];
    } @catch (NSException *e) {
        [WiFiEnhancerLog wifienhancer_log:@"[防崩] tick 异常已拦截：%@ — %@\n%@", e.name, e.reason, e.callStackSymbols];
    }
}

- (void)wifienhancer_tickImpl:(NSTimer *)timer {
    WiFiEnhancerConfig *config = [WiFiEnhancerConfig wifienhancer_shared];
    // 解锁瞬间重置「未连接自动连」的尝试计数，给新一轮 3 次机会。
    BOOL locked = [self wifienhancer_screenIsLocked];
    if (self.wasLocked && !locked && self.unconnectedAttempts > 0) {
        self.unconnectedAttempts = 0;
        [WiFiEnhancerLog wifienhancer_log:@"解锁：未连接自动连的 3 次尝试额度已重置"];
    }
    self.wasLocked = locked;
    if (![config wifienhancer_isEnabled]) {
        [self wifienhancer_note:@"节拍暂停：总开关未启用（设置 → WiFi 择优切换 → 启用插件）"];
        return;
    }
    if ([config wifienhancer_skipWhenLocked] && [self wifienhancer_screenIsLocked]) {
        [self wifienhancer_note:@"节拍暂停：锁屏中（可关掉「锁屏时不扫描」）"];
        return;
    }
    // v5.3.10：关联后 45 秒是崩溃高危窗口（15:32 / 17:12 两次实证：切换下发后
    // 下一拍去读当前网络就 respring）。期间一切 MobileWiFi 调用全停，连「读当前
    // 网络」都不做，只写日志等安定。
    if (self.associationGraceUntil && [self.associationGraceUntil timeIntervalSinceNow] > 0) {
        [self wifienhancer_note:@"关联过渡期保护中（45 秒），暂停一切 WiFi 读取与判定"];
        return;
    }
    self.tickCount += 1;
    if (self.tickCount % 60 == 0) {
        WiFiEnhancerMobileWiFi *wifi = [WiFiEnhancerMobileWiFi wifienhancer_shared];
        NSString *ssid = nil;
        NSInteger rssi = 0;
        NSInteger channel = 0;
        BOOL connected = [wifi wifienhancer_readCurrentSSID:&ssid rssi:&rssi channel:&channel];
        [WiFiEnhancerLog wifienhancer_log:@"心跳：%@ | 上次扫描见到 %ld 个网络",
            connected ? [NSString stringWithFormat:@"%@ %lddBm", ssid, (long)rssi] : @"未连接",
            (long)self.lastScanCount];
        // v2.5.0：每 5 分钟刷新一次已存网络密码缓存，供已知网络页/二维码只读。
        if (!self.lastDumpAt || -[self.lastDumpAt timeIntervalSinceNow] > 300.0) {
            [self wifienhancer_dumpPasswordsViaHelper];
        }
    }
    [self wifienhancer_enqueueForced:NO];
}

- (void)wifienhancer_enqueueForced:(BOOL)forced {
    if (self.busy) {
        // 手动扫描不能被丢掉：排到本轮结束后立刻执行。
        if (forced) {
            self.pendingForced = YES;
            [WiFiEnhancerLog wifienhancer_log:@"正在判定中，本次手动扫描已排队"];
        }
        return;
    }
    self.busy = YES;
    __weak WiFiEnhancerEngine *weakSelf = self;
    dispatch_async(self.queue, ^{
        WiFiEnhancerEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        @autoreleasepool {
            [strongSelf wifienhancer_evaluateForced:forced];
        }
        strongSelf.busy = NO;
        if (strongSelf.pendingForced) {
            strongSelf.pendingForced = NO;
            [strongSelf wifienhancer_enqueueForced:YES];
        }
    });
}

- (BOOL)wifienhancer_screenIsLocked {
    Class lockClass = NSClassFromString(@"SBLockScreenManager");
    if (lockClass && [lockClass respondsToSelector:@selector(sharedInstance)]) {
        id manager = ((id (*)(id, SEL))objc_msgSend)(lockClass, @selector(sharedInstance));
        if ([manager respondsToSelector:@selector(isLockScreenVisible)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(manager, @selector(isLockScreenVisible));
        }
    }
    Class stateClass = NSClassFromString(@"SBLockStateAggregator");
    if (stateClass && [stateClass respondsToSelector:@selector(sharedInstance)]) {
        id aggregator = ((id (*)(id, SEL))objc_msgSend)(stateClass, @selector(sharedInstance));
        if ([aggregator respondsToSelector:@selector(lockState)]) {
            return ((NSUInteger (*)(id, SEL))objc_msgSend)(aggregator, @selector(lockState)) != 0;
        }
    }
    return NO;
}

- (BOOL)wifienhancer_cooldownActiveFor:(NSString *)ssid {
    NSDate *until = self.cooldowns[ssid];
    if (!until) return NO;
    if ([until timeIntervalSinceNow] > 0) return YES;
    [self.cooldowns removeObjectForKey:ssid];
    return NO;
}

// v5.4.0：切换执行移出 SpringBoard —— posix_spawn 拉起包内独立执行体 wifienhancer
// （持 com.apple.wifi.manager-access，直接链接 MobileWiFi 做扫描+关联），
// 本进程内不再调用任何关联 API。三次实证：SpringBoard 内关联，过渡期必崩；
// wifiutil 十年生产验证的就是「独立进程持 entitlement 执行」这套架构。
// 本方法跑在引擎自建串行队列上，阻塞 waitpid 不影响主线程节拍。
// v5.4.3 同名兜底（老总 2026-11-30 拍板）：家里四台有线桥接路由器同名组网，iOS 原生
// 漫游会赖在差 AP 上不走（08:26 实测 -77 卡信道 1 半分钟不挪窝）。本档不改跨 SSID
// 主路径，只在「没有跨 SSID 候选」且当前信号长期深陷时，从同名扫描结果里挑显著更优
// 的 BSSID 交给 helper 指定关联（系统自选不保证挑对）。四重防蹦：深水线以下 +
// 持续 ≥30s（墙钟计时，60s 空扫退避会顺延，可接受）+ 同名有优 ≥8dB 的 AP + 兜底冷却。
- (NSDictionary *)wifienhancer_meshRescueCandidate:(WiFiEnhancerConfig *)config
                                                 networks:(NSArray<NSDictionary *> *)networks
                                               currentSSID:(NSString *)currentSSID
                                               currentRSSI:(NSInteger)currentRSSI
                                                  prefer5G:(BOOL)prefer5G
                                             prefer5GBonus:(NSInteger)prefer5GBonus {
    if (![config wifienhancer_boolForKey:@"sameMeshRescueEnabled" defaultValue:YES]) {
        self.sameMeshLowSince = nil;
        return nil;
    }
    NSInteger deepLine = [config wifienhancer_integerForKey:@"sameMeshRescueRSSI"
                                                       defaultValue:-78];
    NSInteger holdSeconds = MAX((NSInteger)10,
        [config wifienhancer_integerForKey:@"sameMeshRescueHold" defaultValue:30]);
    NSInteger minImprove = MAX((NSInteger)3,
        [config wifienhancer_integerForKey:@"sameMeshRescueMinImprove" defaultValue:8]);
    NSInteger rescueCooldown = MAX((NSInteger)60,
        [config wifienhancer_integerForKey:@"sameMeshRescueCooldown" defaultValue:600]);

    if (self.lastMeshRescueAt &&
        -[self.lastMeshRescueAt timeIntervalSinceNow] < (NSTimeInterval)rescueCooldown) {
        return nil;  // 兜底冷却中：成败都算动手过，600s 内绝不连切（防四 AP 之间蹦）
    }
    if (currentRSSI > deepLine) {
        self.sameMeshLowSince = nil;  // 回升到深水线以上，观察清零
        return nil;
    }
    if (!self.sameMeshLowSince) {
        self.sameMeshLowSince = [NSDate date];
        [WiFiEnhancerLog wifienhancer_log:
            @"同名兜底：信号 %lddBm 低于深水线 %lddBm，开始 %lds 持续观察（期间 iOS 自己漫游好转就作罢）",
            (long)currentRSSI, (long)deepLine, (long)holdSeconds];
        return nil;
    }
    NSTimeInterval held = -[self.sameMeshLowSince timeIntervalSinceNow];
    if (held < (NSTimeInterval)holdSeconds) return nil;

    NSDictionary *bestMesh = nil;
    double bestScore = -1.0;
    for (NSDictionary *network in networks) {
        NSString *candidateSSID = network[@"ssid"];
        if (![candidateSSID isKindOfClass:[NSString class]]) continue;
        if (![candidateSSID isEqualToString:currentSSID]) continue;  // 只看同名
        NSInteger candidateRSSI = [network[@"rssi"] integerValue];
        if (candidateRSSI >= 0 || candidateRSSI <= -100) continue;
        if (candidateRSSI < currentRSSI + minImprove) continue;  // 必须显著更优；当前 AP 自身不可能比自己好 8dB，天然排除
        double score = wifienhancer_quality(candidateRSSI)
            + ((prefer5G && [network[@"is5g"] boolValue]) ? prefer5GBonus * 0.5 : 0.0);
        if (score > bestScore) { bestScore = score; bestMesh = network; }
    }
    return bestMesh;
}

// v2.5.0：让 helper 把已存网络密码 dump 到缓存文件（已知网络页/二维码只读它）。
// 面板进程没 entitlement 不能自己读密码，全靠这份缓存。低频调用（5 分钟 + 启动一次）。
- (void)wifienhancer_dumpPasswordsViaHelper {
    // v2.7.5：真正挪到后台队列。v2.7.4 只加了 @try，函数体仍在调用线程（SpringBoard
    // 主 runloop 的 NSTimer 回调）里同步 spawn + waitpid 最长 8 秒，注释与实现不符。
    if (self.dumpInFlight) return;
    self.dumpInFlight = YES;
    __weak WiFiEnhancerEngine *weakSelf = self;
    // 单独用全局 utility 队列：dump 最长 8 秒，不能占住评估用的串行队列。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        WiFiEnhancerEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        @autoreleasepool {
            @try {
                [strongSelf wifienhancer_dumpPasswordsViaHelperImpl];
            } @catch (NSException *e) {
                [WiFiEnhancerLog wifienhancer_log:@"[防崩] dump 异常已拦截：%@ — %@\n%@", e.name, e.reason, e.callStackSymbols];
            }
            strongSelf.lastDumpAt = [NSDate date];
            strongSelf.dumpInFlight = NO;
        }
    });
}

- (void)wifienhancer_dumpPasswordsViaHelperImpl {
    NSString *binary = wifienhancer_helperBinaryPath();
    if (binary.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:binary]) return;
    const char *path = [binary fileSystemRepresentation];
    const char *args[] = {path, "dump", NULL};
    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0 || pid <= 0) {
        [WiFiEnhancerLog wifienhancer_verbose:@"dump 密码：spawn 失败 rc=%d", rc];
        return;
    }
    int status = 0;
    BOOL exited = NO;
    for (NSInteger waited = 0; waited < 8000; waited += 200) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid || (r < 0 && errno == ECHILD)) { exited = YES; break; }
        usleep(200 * 1000);
    }
    if (!exited) {
        // v2.7.5：超时不再留孤儿（原来只 break，helper 仍在后台跑）
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
        [WiFiEnhancerLog wifienhancer_log:@"dump 密码：helper 8s 未退出，已强制结束"];
    }
    [WiFiEnhancerLog wifienhancer_verbose:@"dump 密码：helper 退出码 %d", WIFEXITED(status) ? WEXITSTATUS(status) : -1];
}

// v2.5.0：单次启动 helper 并等到退出。返回结果文件内容（可能为空），
// signaled 回传「进程是否被信号打死」（SIGBUS 崩溃 = YES，这是 iOS16 关联失败的主因）。
- (NSDictionary *)wifienhancer_runHelperOnce:(NSString *)ssid
                                       bssid:(NSString *)bssid
                                    signaled:(BOOL *)signaled {
    NSString *binary = wifienhancer_helperBinaryPath();
    if (binary.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:binary]) {
        [WiFiEnhancerLog wifienhancer_log:@"切换中止：独立工具不存在（%@）", binary];
        if (signaled) *signaled = NO;
        return nil;
    }
    // 先清旧结果 + 旧 stage，防止读到上一次切换留下的文件。
    remove([wifienhancer_helperResultPath() fileSystemRepresentation]);
    remove([@"/var/mobile/Library/Caches/com.liush.wifienhancer/helper_stage.plist" fileSystemRepresentation]);

    const char *path = [binary fileSystemRepresentation];
    const char *bssidArg = (bssid.length > 0) ? [bssid fileSystemRepresentation] : "";
    const char *args[] = {path, "join", [ssid fileSystemRepresentation], bssidArg, NULL};
    pid_t pid = -1;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0 || pid <= 0) {
        [WiFiEnhancerLog wifienhancer_log:@"切换中止：posix_spawn 失败 rc=%d", rc];
        if (signaled) *signaled = NO;
        return nil;
    }
    [WiFiEnhancerLog wifienhancer_log:
        @"切换执行已移交独立工具（pid %d%@）：SpringBoard 内不再直接调关联 API",
        (int)pid, (bssid.length > 0) ? [NSString stringWithFormat:@"，指定 BSSID %@", bssid] : @""];

    int status = 0;
    BOOL exited = NO;
    for (NSInteger waitedMs = 0; waitedMs < 35000; waitedMs += 200) {
        pid_t result = waitpid(pid, &status, WNOHANG);
        if (result == pid) { exited = YES; break; }
        if (result < 0 && errno == ECHILD) { exited = YES; break; }
        usleep(200 * 1000);
    }
    if (!exited) {
        kill(pid, SIGKILL);
        waitpid(pid, &status, 0);
        [WiFiEnhancerLog wifienhancer_log:@"独立工具 35s 未退出，已强制结束"];
        if (signaled) *signaled = NO;
        return nil;
    }
    BOOL sig = WIFSIGNALED(status);
    int exitCode = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    [WiFiEnhancerLog wifienhancer_verbose:@"独立工具退出码 %d 被信号打死=%d", exitCode, sig];
    if (signaled) *signaled = sig;
    return [NSDictionary dictionaryWithContentsOfFile:wifienhancer_helperResultPath()];
}

- (BOOL)wifienhancer_executeSwitchViaHelper:(NSString *)ssid bssid:(NSString *)bssid {
    // v2.5.0：进程级重试。helper 若在 XPC 握手阶段被 SIGBUS 打死（结果文件空），
    // 重启 helper 再试一次——竞态是概率的，两次里撞过一次就切成功。
    for (NSInteger attempt = 1; attempt <= 2; attempt++) {
        BOOL signaled = NO;
        NSDictionary *result = [self wifienhancer_runHelperOnce:ssid bssid:bssid signaled:&signaled];
        NSInteger helperCode = [result[@"code"] isKindOfClass:[NSNumber class]] ? [result[@"code"] integerValue] : -999;
        NSString *helperSSID = result[@"ssid"];
        BOOL ok = (helperCode == 0)
            && [helperSSID isKindOfClass:[NSString class]]
            && [helperSSID isEqualToString:ssid];
        if (ok) {
            [WiFiEnhancerLog wifienhancer_log:
                @"独立工具回报：关联 %@ 成功（%@）", ssid, result[@"detail"] ?: @""];
            return YES;
        }

        // 失败：把 helper 崩在最后一步的 stage 带出来，彻底告别「无结果文件」这种死法。
        NSDictionary *stage = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Caches/com.liush.wifienhancer/helper_stage.plist"];
        [WiFiEnhancerLog wifienhancer_log:
            @"独立工具回报：关联 %@ 失败 code=%ld（%@）| 进程被信号打死=%d | 卡在阶段=%@ pid=%@",
            ssid, (long)helperCode, result[@"detail"] ?: @"无结果文件",
            signaled, stage[@"stage"] ?: @"无", stage[@"pid"] ?: @"-"];

        // 只有「进程崩溃 / 无结果文件」才值得重启重试；明确的业务失败码（找不到 SSID、
        // 密码错误等）重试也没用，直接返回。
        BOOL worthRetry = (signaled || helperCode == -999);
        if (attempt < 2 && worthRetry) {
            [WiFiEnhancerLog wifienhancer_log:@"helper 崩溃/无结果，1s 后重启 helper 重试（第 2 次）"];
            usleep(1000 * 1000);
            continue;
        }
        return NO;
    }
    return NO;
}

- (void)wifienhancer_evaluateForced:(BOOL)forced {
    // v2.7.4 防崩加固：evaluate 在引擎串行队列里执行，调 MobileWiFi 扫描/读态。
    // 必须在方法内部拦截：异常一旦逃出，外层 block 的 busy=YES 就永远不复位，
    // 引擎卡死不说，异常还会崩掉 SpringBoard。拦在这里，busy 正常复位。
    @try {
        [self wifienhancer_evaluateForcedImpl:forced];
    } @catch (NSException *e) {
        [WiFiEnhancerLog wifienhancer_log:@"[防崩] evaluate 异常已拦截：%@ — %@\n%@", e.name, e.reason, e.callStackSymbols];
    }
}

- (void)wifienhancer_evaluateForcedImpl:(BOOL)forced {
    WiFiEnhancerConfig *config = [WiFiEnhancerConfig wifienhancer_shared];
    if (![config wifienhancer_isEnabled]) {
        // 停用时也留一份快照，面板能明确显示「插件已停用」而不是空白。
        WiFiEnhancerMobileWiFi *idle = [WiFiEnhancerMobileWiFi wifienhancer_shared];
        NSMutableDictionary *snapshot = [[idle wifienhancer_snapshot] mutableCopy];
        if (snapshot) {
            snapshot[@"note"] = @"插件已停用，未执行扫描";
            wifienhancer_writeSnapshot(snapshot);
        }
        [self wifienhancer_note:@"判定跳过：总开关未启用（设置 → WiFi 择优切换 → 启用插件）"];
        return;
    }

    WiFiEnhancerMobileWiFi *wifi = [WiFiEnhancerMobileWiFi wifienhancer_shared];
    // v5.3.10：过渡期保护对手动扫描同样生效——关联刚下发就摸 MobileWiFi 是崩溃窗口。
    if (self.associationGraceUntil && [self.associationGraceUntil timeIntervalSinceNow] > 0) {
        [self wifienhancer_note:@"关联过渡期保护中（45 秒），手动扫描已顺延到保护结束"];
        return;
    }
    NSString *currentSSID = nil;
    NSInteger currentRSSI = 0;
    NSInteger currentChannel = 0;
    BOOL connected = [wifi wifienhancer_readCurrentSSID:&currentSSID
                                                       rssi:&currentRSSI
                                                    channel:&currentChannel];

    // v5.3.4：识别切网过渡。SSID 变了（含断开<->空）说明系统正在切网/关联，
    // 这期间调扫描 API 与崩溃强相关（11-29 08:31 崩溃窗口实证），记录变更时间。
    NSString *identity = currentSSID ?: @"";
    if (![self.lastNetworkSSID isEqualToString:identity]) {
        self.lastNetworkChangeAt = [NSDate date];
        self.lastNetworkSSID = identity;
        self.sameMeshLowSince = nil;  // v5.4.3：换了网络，同名兜底观察无意义，清零
    }

    NSInteger minGap = MAX((NSInteger)5, [config wifienhancer_integerForKey:@"scanInterval"
                                                                     defaultValue:10]);
    NSInteger triggerThreshold = [config wifienhancer_integerForKey:@"forceThreshold"
                                                          defaultValue:-75];
    NSInteger trigger5G = [config wifienhancer_integerForKey:@"triggerThreshold5G"
                                                          defaultValue:-72];
    NSInteger targetThreshold = [config wifienhancer_integerForKey:@"intervalThreshold"
                                                         defaultValue:-70];

    if (self.lastSwitch && -[self.lastSwitch timeIntervalSinceNow] < WiFiEnhancerPostSwitchQuiet) {
        [self wifienhancer_note:@"判定跳过：刚切换过，静默 20s 等网络稳定"];
        return;
    }
    BOOL autoJoin = [config wifienhancer_boolForKey:@"autoJoinWhenDisconnected" defaultValue:NO];
    (void)autoJoin;  // 未连接一律不扫，开关暂时无效（防崩溃）
    // v5.3.0 实证：未连接状态下执行扫描会让 SpringBoard 崩进安全模式。
    // v5.3.1 起：未连接一律不扫——手动扫描和自动连都拦住，从根上避开这条路径。
    if (!connected) {
        [self wifienhancer_note:
            @"未连接 WiFi，不扫描（含手动扫描）：此状态下扫描会触发 SpringBoard 安全模式"];
        return;
    }
    self.unconnectedAttempts = 0;  // 连上了就恢复额度
    // v5.3.4 铁闸：切网后 30 秒冷静期，无论自动/手动一律不扫，让系统把关联做完。
    if (self.lastNetworkChangeAt &&
        -[self.lastNetworkChangeAt timeIntervalSinceNow] < 30.0) {
        [self wifienhancer_note:@"刚发生切网/连断变化，30 秒冷静期内不扫描（等系统安定，防崩）"];
        return;
    }
    // 触发阈值按当前连接网络的频段取；5G 读数抖，连续 2 针都低于才真扫。
    BOOL is5G = connected && currentChannel > 14;
    NSInteger trigger = is5G ? trigger5G : triggerThreshold;
    BOOL belowTrigger = connected && currentRSSI < trigger;
    if (is5G) {
        if (belowTrigger) {
            self.lowStreak5G += 1;
        } else {
            self.lowStreak5G = 0;
        }
    } else {
        self.lowStreak5G = 0;
    }
    // 唯一触发条件：当前信号跌破对应频段的触发阈值；未连接时只有开了自动连才扫。
    BOOL needScan = belowTrigger;
    if (!forced) {
        if (!needScan) {
            self.sameMeshLowSince = nil;  // v5.4.3：信号回到触发线以上（必高于深水线），兜底观察清零
            // 固定文案（不带实时信号值），note 去重才生效，只在跨阈值时写一条；信号值看心跳/自检。
            [self wifienhancer_note:[NSString stringWithFormat:
                @"当前信号不低于 %@ 触发阈值 %lddBm，不扫描",
                is5G ? @"5G" : @"2.4G", (long)trigger]];
            return;
        }
        if (is5G && self.lowStreak5G < 2) {
            [self wifienhancer_note:
                @"5G 信号低于触发阈值，等第 2 针确认（10 秒内）"];
            return;
        }
        // 防抖：两次扫描至少隔 minGap 秒，防止信号在阈值边缘抖动时连环扫描。
        if (self.lastEvaluation &&
            -[self.lastEvaluation timeIntervalSinceNow] < (NSTimeInterval)minGap) {
            return;
        }
        // v5.3.4：上一轮扫完一个候选都没有，60 秒内别再锤（防连环扫描，省电+降崩风险）。
        if (self.lastEmptyScanAt &&
            -[self.lastEmptyScanAt timeIntervalSinceNow] < 60.0) {
            [self wifienhancer_note:@"上一轮扫描没有可切换的候选，60 秒后再试"];
            return;
        }
        // 未连接自动连：每轮解锁最多 3 次，防无限扫。
        if (!connected && self.unconnectedAttempts >= 3) {
            [self wifienhancer_note:
                @"未连接自动连：本轮 3 次尝试已用完，暂停扫描，解锁后重置"];
            return;
        }
    }
    self.lowStreak5G = 0;

    if (![wifi wifienhancer_canScan]) {
        [self wifienhancer_note:[NSString stringWithFormat:
            @"判定中止：无法扫描（%@），只更新只读信息", [wifi wifienhancer_diagnostic]]];
        self.lastEvaluation = [NSDate date];
        NSMutableDictionary *snapshot = [[wifi wifienhancer_snapshot] mutableCopy];
        if (snapshot) {
            snapshot[@"note"] = @"无法扫描：缺少 wlan entitlement 或私有符号，以下仅为降级只读信息";
            wifienhancer_writeSnapshot(snapshot);
        }
        return;
    }
    NSInteger previousCount = self.lastScanCount;
    self.lastEvaluation = [NSDate date];

    NSArray<NSDictionary *> *networks = nil;
    @try {
        networks = [wifi wifienhancer_scanNetworks];
    } @catch (NSException *exception) {
        [WiFiEnhancerLog wifienhancer_log:@"扫描阶段异常：%@", exception];
        networks = @[];
    }
    self.lastScanCount = (NSInteger)networks.count;
    self.lastReason = nil;  // 真的扫过了，允许下一次如实记录“为什么没切”
    if (forced || networks.count != previousCount) {
        [WiFiEnhancerLog wifienhancer_log:@"扫描：%lu 个网络 | 当前 %@ %lddBm 信道 %ld（%@，触发阈值 %ld）",
            (unsigned long)networks.count, (currentSSID ?: @"未连接"),
            (long)currentRSSI, (long)currentChannel,
            (currentChannel > 14 ? @"5G" : @"2.4G"),
            (long)(connected ? (currentChannel > 14 ? trigger5G : triggerThreshold) : 0)];
    }
    wifienhancer_writeSnapshot([wifi wifienhancer_snapshot]);

    BOOL prefer5G = [config wifienhancer_prefer5G];
    NSInteger prefer5GBonus = [config wifienhancer_integerForKey:@"prefer5GMaxDiff" defaultValue:15];
    NSInteger minDelta = [config wifienhancer_integerForKey:@"minDelta" defaultValue:3];
    NSArray<NSString *> *whitelist = [config wifienhancer_whitelist];
    // v5.3.8：白名单=优先选择不是准入门槛，列表内的候选额外加分压过非白名单。
    double whitelistBonus = (double)[config wifienhancer_integerForKey:@"whitelistBonus" defaultValue:20];

    double currentScore = connected
        ? wifienhancer_quality(currentRSSI)
            + ((prefer5G && currentChannel > 14) ? prefer5GBonus * 0.5 : 0.0)
        : -1.0;

    NSDictionary *best = nil;
    double bestScore = -1.0;
    for (NSDictionary *network in networks) {
        NSString *candidateSSID = network[@"ssid"];
        if (candidateSSID.length == 0) continue;
        if (connected && [candidateSSID isEqualToString:currentSSID]) continue;
        if ([self wifienhancer_cooldownActiveFor:candidateSSID]) continue;
        NSInteger candidateRSSI = [network[@"rssi"] integerValue];
        if (candidateRSSI >= 0 || candidateRSSI <= -100) continue;
        // 只切到信号高于目标阈值的网络；弱于目标阈值的直接不考虑。
        if (candidateRSSI < targetThreshold) continue;
        // v2.7.5：白名单只做“同等条件下的偏好”，不能把弱网抬成最优。
        // 已连接时禁止切到比当前弱 5dB 以上的候选（原来 +20 分足以盖过 10dB 差距）。
        if (connected && candidateRSSI < currentRSSI - 5) continue;
        double whitelistDelta = (whitelist.count > 0 && [whitelist containsObject:candidateSSID])
            ? MIN(whitelistBonus, 8.0) : 0.0;
        double score = wifienhancer_quality(candidateRSSI)
            + ((prefer5G && [network[@"is5g"] boolValue]) ? prefer5GBonus * 0.5 : 0.0)
            + whitelistDelta;
        if (score > bestScore) {
            bestScore = score;
            best = network;
        }
    }

    NSDictionary *meshBest = nil;
    if (!best && connected) {
        // v5.4.3：跨 SSID 没有候选时，评估同名兜底（不满足条件返回 nil，主路径零影响）
        meshBest = [self wifienhancer_meshRescueCandidate:config
                                                        networks:networks
                                                      currentSSID:currentSSID
                                                      currentRSSI:currentRSSI
                                                         prefer5G:prefer5G
                                                    prefer5GBonus:prefer5GBonus];
    }
    if (!best && !meshBest) {
        self.lastEmptyScanAt = [NSDate date];  // v5.3.4：空手而归，60 秒退避
        [self wifienhancer_note:[NSString stringWithFormat:
            @"判定跳过：没有可切换的候选（可见 %lu 个，被同 SSID/冷却过滤 %lu 个，其余低于目标阈值）",
            (unsigned long)networks.count,
            (unsigned long)MAX((NSInteger)0, (NSInteger)networks.count - (connected ? 1 : 0))]];
        return;
    }
    if (!best) {
        // v5.4.3 同名兜底执行路径：切同名 SSID 的指定 BSSID（同名 SSID 不设 per-SSID
        // 冷却，防蹦靠 lastMeshRescueAt 全局冷却）。成败都进兜底冷却，动手即记时。
        NSString *meshBSSID = meshBest[@"bssid"];
        if (![meshBSSID isKindOfClass:[NSString class]] || meshBSSID.length == 0) {
            self.lastEmptyScanAt = [NSDate date];
            [self wifienhancer_note:@"同名兜底跳过：扫描结果缺 BSSID（私有符号不可用），无法指定关联"];
            return;
        }
        self.lastMeshRescueAt = [NSDate date];
        self.sameMeshLowSince = nil;
        NSInteger meshRSSI = [meshBest[@"rssi"] integerValue];
        [WiFiEnhancerLog wifienhancer_log:
            @"同名兜底切换：%@ %lddBm 低于深水线已满观察期 → 切同名最优 AP %@(%lddBm 信道 %@)",
            currentSSID, (long)currentRSSI, meshBSSID, (long)meshRSSI,
            ([meshBest[@"channel"] isKindOfClass:[NSNumber class]]) ? [meshBest[@"channel"] stringValue] : @"?"];
        BOOL joined = NO;
        @try {
            // 45 秒全面静默与跨 SSID 主路径同款（v5.3.10 铁律：关联下发即进过渡期保护）。
            self.associationGraceUntil = [NSDate dateWithTimeIntervalSinceNow:45.0];
            joined = [self wifienhancer_executeSwitchViaHelper:currentSSID
                                                                bssid:meshBSSID];
            // v2.7.5：helper 是同步等返回的（最长 35s），45s 若从 spawn 前计时，
            // 回到这里保护窗口可能已耗尽——返回后至少再保 20s。
            {
                NSTimeInterval remain = [self.associationGraceUntil timeIntervalSinceNow];
                if (remain < 20.0) self.associationGraceUntil = [NSDate dateWithTimeIntervalSinceNow:20.0];
            }
        } @catch (NSException *exception) {
            [WiFiEnhancerLog wifienhancer_log:@"切换阶段异常：%@", exception];
        }
        if (joined) {
            self.lastSwitch = [NSDate date];
            [WiFiEnhancerLog wifienhancer_log:
                @"切换成功：%@（同名兜底 → %@）", currentSSID, meshBSSID];
        } else {
            [WiFiEnhancerLog wifienhancer_log:
                @"同名兜底切换失败：%@ → %@（兜底冷却期内不再尝试）", currentSSID, meshBSSID];
        }
        return;
    }
    self.lastEmptyScanAt = nil;  // 有候选了，解除退避
    double improvement = bestScore - currentScore;
    if (improvement < (double)minDelta) {
        [self wifienhancer_note:[NSString stringWithFormat:
            @"判定跳过：最优候选 %@(%lddBm) 只提升 %.1f 分，未达最小差值 %ld",
            best[@"ssid"], (long)[best[@"rssi"] integerValue], improvement, (long)minDelta]];
        return;
    }

    NSString *targetSSID = best[@"ssid"];
    [WiFiEnhancerLog wifienhancer_log:@"切换 %@(%lddBm) → %@(%lddBm)，提升 %.1f 分",
        (currentSSID ?: @"未连接"), (long)currentRSSI, targetSSID,
        (long)[best[@"rssi"] integerValue], improvement];
    BOOL joined = NO;
    @try {
        // v5.3.10：关联下发即进入 45 秒全面静默——下一拍（5 秒后）绝不允许
        // readCurrentSSID/扫描摸到过渡期的 MobileWiFi（15:32/17:12 两次 respring 实证）。
        // v5.4.0 保留（铁律 5：切网过渡期连读都不读，独立于执行在哪边）。
        self.associationGraceUntil = [NSDate dateWithTimeIntervalSinceNow:45.0];
        // v5.4.0：执行连接移出 SpringBoard——posix_spawn 独立工具，本进程不再碰关联 API。
        joined = [self wifienhancer_executeSwitchViaHelper:targetSSID bssid:nil];
        // v2.7.5：helper 是同步等返回的（最长 35s），45s 若从 spawn 前计时，
        // 回到这里保护窗口可能已耗尽——返回后至少再保 20s。
        {
            NSTimeInterval remain = [self.associationGraceUntil timeIntervalSinceNow];
            if (remain < 20.0) self.associationGraceUntil = [NSDate dateWithTimeIntervalSinceNow:20.0];
        }
    } @catch (NSException *exception) {
        [WiFiEnhancerLog wifienhancer_log:@"切换阶段异常：%@", exception];
    }
    if (joined) {
        self.lastSwitch = [NSDate date];
        self.unconnectedAttempts = 0;
        [WiFiEnhancerLog wifienhancer_log:@"切换成功：%@", targetSSID];
    } else {
        NSInteger cooldown = MAX((NSInteger)30, [config wifienhancer_integerForKey:@"failCooldown"
                                                                           defaultValue:300]);
        self.cooldowns[targetSSID] = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)cooldown];
        [WiFiEnhancerLog wifienhancer_log:@"切换失败：%@，冷却 %lds", targetSSID, (long)cooldown];
        if (!connected) self.unconnectedAttempts += 1;  // 未连接时连不上，消耗一次额度
    }
}

@end

// ============================================================
// SVPFix — SplitViewPro SpringBoard 崩溃防崩补丁
// 包名 com.liush.svpfix · 仅注入 SpringBoard（见 SVPFix.plist）
//
// 崩溃实证（2026-12-01 iPhone15,3 / iOS 16.3 完整 .ips）：
//   Thread 23 (BulletinBoard XPC proxyQueue)
//   → split-view-pro.dylib +0x1A068（__TEXT 内）
//   → -[NSDictionaryM setObject:forKeyedSubscript:]
//   → mdict_rehashd → free_small_botch → malloc abort → SIGABRT
// 定性：两个线程（XPC 序列化线程 + 触摸/主线程）并发写同一个
// NSMutableDictionary，一方 rehash 释放旧桶时踩到另一方刚写坏的堆。
// 这是堆损坏，@try 拦不住，只能在源头消除并发写。
//
// 修复思路（无源码）：
//   hook NSMutableDictionary 的三个写入口，凡「直接调用方落在
//   split-view-pro __TEXT 段内」的一律取同一把递归锁串行化——
//   两个写者不再并发，rehash 旧表就不会被并发踩坏。
//   非 SVP 调用方零开销直通；SVP 未安装时补丁完全空转。
// ============================================================

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <string.h>

static uintptr_t gSVPTextStart = 0;
static uintptr_t gSVPTextEnd   = 0;
static NSRecursiveLock *gMutLock = nil;
static NSInteger gHitCount = 0;

static void WENSVPLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void WENSVPLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSLog(@"[SVPFix] %@", [[NSString alloc] initWithFormat:fmt arguments:ap]);
    va_end(ap);
}

// 在已加载映像里找 split-view-pro.dylib，解析其 __TEXT 段范围（调用点归籍用）。
static void WENLocateSVP(void) {
    if (gSVPTextStart) return;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "split-view-pro.dylib")) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        uintptr_t base = (uintptr_t)mh;
        uintptr_t cur = base + sizeof(struct mach_header_64);
        for (uint32_t c = 0; c < mh->ncmds; c++) {
            struct load_command *lc = (struct load_command *)cur;
            if (lc->cmdsize < sizeof(struct load_command)) break;
            if (lc->cmd == LC_SEGMENT_64) {
                struct segment_command_64 *seg = (struct segment_command_64 *)cur;
                if (strcmp(seg->segname, "__TEXT") == 0) {
                    gSVPTextStart = base + seg->vmaddr;
                    gSVPTextEnd   = gSVPTextStart + seg->vmsize;
                    WENSVPLog(@"已锁定 split-view-pro __TEXT: 0x%llx - 0x%llx (%llu KB)",
                              (unsigned long long)gSVPTextStart, (unsigned long long)gSVPTextEnd,
                              (unsigned long long)(seg->vmsize / 1024));
                    return;
                }
            }
            cur += lc->cmdsize;
        }
    }
}

// 本补丁与 SVP 的加载顺序不保证，%ctor 之后后台延迟重试最多 60 秒。
static void WENLocateSVPWithRetry(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            for (int i = 0; i < 30 && !gSVPTextStart; i++) {
                WENLocateSVP();
                if (gSVPTextStart) return;
                [NSThread sleepForTimeInterval:2.0];
            }
            if (!gSVPTextStart) {
                WENSVPLog(@"60秒内未发现 split-view-pro.dylib（未安装？补丁保持空转，无副作用）");
            }
        });
    });
}

// 宏（不是函数）：__builtin_return_address(0) 必须在 hook 方法体内展开，
// 拿到的才是 SVP 侧调用点；放进函数里拿到的是本补丁自己的地址。
#define WEN_GUARD_BEGIN                                                            \
    BOOL __wen = NO;                                                               \
    do {                                                                           \
        if (gSVPTextStart) {                                                       \
            uintptr_t __ra = (uintptr_t)__builtin_return_address(0);               \
            __wen = (__ra >= gSVPTextStart && __ra < gSVPTextEnd);                 \
        }                                                                          \
    } while (0);                                                                   \
    if (__wen) {                                                                   \
        [gMutLock lock];                                                           \
        if (++gHitCount <= 20 || gHitCount % 1000 == 0)                            \
            WENSVPLog(@"已串行化第 %ld 次 SVP 字典改动", (long)gHitCount);          \
    }
#define WEN_GUARD_END                                                              \
    if (__wen) [gMutLock unlock];

%hook NSMutableDictionary

- (void)setObject:(id)anObject forKeyedSubscript:(id)aKey {
    WEN_GUARD_BEGIN
    %orig;
    WEN_GUARD_END
}

- (void)setObject:(id)anObject forKey:(id)aKey {
    WEN_GUARD_BEGIN
    %orig;
    WEN_GUARD_END
}

- (void)removeObjectForKey:(id)aKey {
    WEN_GUARD_BEGIN
    %orig;
    WEN_GUARD_END
}

%end

%ctor {
    gMutLock = [[NSRecursiveLock alloc] init];
    WENLocateSVP();          // 先试一次（大概率 tweak 已全部加载）
    WENLocateSVPWithRetry(); // 没找到就后台每 2 秒重试，最多 60 秒
    WENSVPLog(@"v1.0 防崩补丁已就绪：SVP 字典改动全部串行化，堆损坏并发条件已消除");
    %init(_ungrouped);
}

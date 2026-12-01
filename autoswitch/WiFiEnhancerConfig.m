#import "WiFiEnhancerConfig.h"
#import "WiFiEnhancerPreferences.h"

@interface WiFiEnhancerConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void wifienhancer_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    WiFiEnhancerConfig *config = (__bridge WiFiEnhancerConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config wifienhancer_reload];
    });
}

@implementation WiFiEnhancerConfig

+ (instancetype)wifienhancer_shared {
    static WiFiEnhancerConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.liush.wifienhancer.autoswitch-config", DISPATCH_QUEUE_SERIAL);
        [self wifienhancer_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, wifienhancer_preferencesDidChange,
            (__bridge CFStringRef)WiFiEnhancerPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self wifienhancer_reload]; });
    }
    return self;
}

- (void)wifienhancer_reload {
    self.snapshot = wifienhancer_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:WiFiEnhancerPreferencesChanged object:self];
    });
}

- (id)wifienhancer_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)wifienhancer_isEnabled {
    id value = [self wifienhancer_valueForKey:@"AutoSwitch" defaultValue:@(NO)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

- (NSInteger)wifienhancer_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue {
    id value = [self wifienhancer_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value integerValue];
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value integerValue];
    return defaultValue;
}

- (BOOL)wifienhancer_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue {
    id value = [self wifienhancer_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    return defaultValue;
}

- (NSString *)wifienhancer_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue {
    id value = [self wifienhancer_valueForKey:key defaultValue:nil];
    return [value isKindOfClass:[NSString class]] ? value : defaultValue;
}

- (BOOL)wifienhancer_debugLog {
    return [self wifienhancer_boolForKey:@"debugLog" defaultValue:NO];
}

- (BOOL)wifienhancer_skipWhenLocked {
    return [self wifienhancer_boolForKey:@"skipWhenLocked" defaultValue:YES];
}

- (BOOL)wifienhancer_prefer5G {
    return [self wifienhancer_boolForKey:@"prefer5G" defaultValue:YES];
}

- (NSArray<NSString *> *)wifienhancer_whitelist {
    NSString *raw = [self wifienhancer_stringForKey:@"whitelist" defaultValue:@""];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    for (NSString *part in [raw componentsSeparatedByCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@",，;；\n"]]) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0) [result addObject:trimmed];
    }
    return result;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end

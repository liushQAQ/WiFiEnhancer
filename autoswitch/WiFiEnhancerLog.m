#import "WiFiEnhancerLog.h"
#import "WiFiEnhancerConfig.h"
#import <pthread.h>

static NSString * const WiFiEnhancerLogDirectory = @"/var/mobile/Library/Logs";
static NSString * const WiFiEnhancerLogFile = @"/var/mobile/Library/Logs/com.liush.wifienhancer.log";
static const unsigned long long WiFiEnhancerLogMaxBytes = 256 * 1024;
static const NSInteger WiFiEnhancerLogKeepLines = 400;

@implementation WiFiEnhancerLog

+ (NSString *)wifienhancer_path {
    return WiFiEnhancerLogFile;
}

+ (void)wifienhancer_append:(NSString *)line {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    @autoreleasepool {
        NSFileManager *manager = [NSFileManager defaultManager];
        if (![manager fileExistsAtPath:WiFiEnhancerLogDirectory]) {
            [manager createDirectoryAtPath:WiFiEnhancerLogDirectory
               withIntermediateDirectories:YES attributes:nil error:NULL];
        }
        NSDictionary *attributes = [manager attributesOfItemAtPath:WiFiEnhancerLogFile error:NULL];
        if ([attributes fileSize] > WiFiEnhancerLogMaxBytes) {
            NSString *existing = [NSString stringWithContentsOfFile:WiFiEnhancerLogFile
                                    encoding:NSUTF8StringEncoding error:NULL] ?: @"";
            NSArray<NSString *> *lines = [existing componentsSeparatedByString:@"\n"];
            NSUInteger start = lines.count > (NSUInteger)WiFiEnhancerLogKeepLines
                ? lines.count - (NSUInteger)WiFiEnhancerLogKeepLines : 0;
            NSString *trimmed = [[lines subarrayWithRange:NSMakeRange(start, lines.count - start)]
                                 componentsJoinedByString:@"\n"];
            [trimmed writeToFile:WiFiEnhancerLogFile atomically:YES
                        encoding:NSUTF8StringEncoding error:NULL];
        }
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (![manager fileExistsAtPath:WiFiEnhancerLogFile]) {
            [data writeToFile:WiFiEnhancerLogFile atomically:YES];
        } else {
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:WiFiEnhancerLogFile];
            @try {
                [handle seekToEndOfFile];
                [handle writeData:data];
            } @catch (__unused NSException *exception) {
            } @finally {
                [handle closeFile];
            }
        }
    }
    pthread_mutex_unlock(&lock);
}

+ (NSString *)wifienhancer_stamp {
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm:ss";
    });
    return [formatter stringFromDate:[NSDate date]];
}

+ (void)wifienhancer_log:(NSString *)format, ... {
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [self wifienhancer_append:[NSString stringWithFormat:@"%@ %@\n",
                                    [self wifienhancer_stamp], body]];
}

+ (void)wifienhancer_verbose:(NSString *)format, ... {
    if (![[WiFiEnhancerConfig wifienhancer_shared] wifienhancer_debugLog]) {
        return;
    }
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [self wifienhancer_append:[NSString stringWithFormat:@"%@ · %@\n",
                                    [self wifienhancer_stamp], body]];
}

+ (NSString *)wifienhancer_tailWithLines:(NSInteger)lines {
    NSString *content = [NSString stringWithContentsOfFile:WiFiEnhancerLogFile
                            encoding:NSUTF8StringEncoding error:NULL];
    if (content.length == 0) {
        return @"";
    }
    NSArray<NSString *> *all = [content componentsSeparatedByString:@"\n"];
    NSInteger count = (NSInteger)all.count;
    NSInteger start = lines > 0 && count > lines ? count - lines : 0;
    return [[all subarrayWithRange:NSMakeRange((NSUInteger)start, (NSUInteger)(count - start))]
            componentsJoinedByString:@"\n"];
}

+ (void)wifienhancer_clear {
    [[NSFileManager defaultManager] removeItemAtPath:WiFiEnhancerLogFile error:NULL];
}

@end

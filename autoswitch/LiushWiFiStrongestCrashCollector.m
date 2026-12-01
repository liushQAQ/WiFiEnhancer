#import "LiushWiFiStrongestCrashCollector.h"

// 从一份 .ips 文本里提取摘要行（时间/进程/类型/原因/终止/Culprit）。
// .ips 格式：第一行是 JSON 头，之后是 JSON 正文；老格式是纯文本，读不到就返回提示。
static NSString *liush_wifistrongest_crashSummary(NSString *raw) {
    if (raw.length == 0) return @"（文件读取失败）";
    NSRange firstLineRange = [raw rangeOfString:@"\n"];
    NSString *headerLine = (firstLineRange.location == NSNotFound)
        ? raw : [raw substringToIndex:firstLineRange.location];
    NSMutableString *out = [NSMutableString string];

    // 第一行 JSON 头（含 timestamp）。
    NSData *headerData = [headerLine dataUsingEncoding:NSUTF8StringEncoding];
    id header = headerData ? [NSJSONSerialization JSONObjectWithData:headerData options:0 error:NULL] : nil;
    if ([header isKindOfClass:[NSDictionary class]] && header[@"timestamp"]) {
        [out appendFormat:@"头部时间戳: %@\n", header[@"timestamp"]];
    }

    // JSON 正文。
    if (firstLineRange.location != NSNotFound && firstLineRange.location < raw.length - 1) {
        NSString *body = [raw substringFromIndex:NSMaxRange(firstLineRange)];
        id obj = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding]
                                                 options:0 error:NULL];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            if (obj[@"captureTime"]) [out appendFormat:@"时间: %@\n", obj[@"captureTime"]];
            if (obj[@"procName"]) [out appendFormat:@"进程: %@\n", obj[@"procName"]];
            NSDictionary *exc = obj[@"exception"];
            if ([exc isKindOfClass:[NSDictionary class]]) {
                if (exc[@"type"]) [out appendFormat:@"类型: %@\n", exc[@"type"]];
                id reason = exc[@"reason"];
                if ([reason isKindOfClass:[NSArray class]]) {
                    reason = [reason componentsJoinedByString:@" | "];
                }
                if ([reason isKindOfClass:[NSString class]]) {
                    [out appendFormat:@"原因: %@\n", reason];
                }
            }
            NSDictionary *term = obj[@"termination"];
            if ([term isKindOfClass:[NSDictionary class]]) {
                [out appendFormat:@"终止: %@ code %@\n", term[@"indicator"] ?: @"", term[@"code"] ?: @""];
            }
            if (obj[@"culprit"]) [out appendFormat:@"Culprit: %@\n", obj[@"culprit"]];
        }
    }

    // 兜底：正文文本里直接找 Culprit 行（部分工具格式化后才写这个字段）。
    if ([out rangeOfString:@"Culprit"].location == NSNotFound) {
        NSRange r = [raw rangeOfString:@"Culprit:[ ]*[^\\n\\r]+"
                               options:NSRegularExpressionSearch];
        if (r.location != NSNotFound) {
            NSString *line = [raw substringWithRange:r];
            line = [line stringByReplacingOccurrencesOfString:@"Culprit:" withString:@"Culprit:"];
            [out appendFormat:@"%@\n", line];
        }
    }
    if (out.length == 0) return @"（非 JSON 格式或无异常字段，详见最新一份全文）";
    return out;
}

// 枚举崩溃目录全部 .ips，按修改时间倒序。CollectCrashReports 与分享面板共用。
NSArray<NSDictionary *> *LiushWiFiStrongestCrashFileList(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *dirs = @[@"/var/mobile/Library/Logs/CrashReporter",
                      @"/var/mobile/Library/Logs/CrashReporter/Retired"];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    for (NSString *dir in dirs) {
        NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
        if (!names) continue;
        for (NSString *name in names) {
            if (![name.pathExtension.lowercaseString isEqualToString:@"ips"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
            NSDate *mtime = attrs[NSFileModificationDate] ?: [NSDate distantPast];
            [files addObject:@{@"path": full, @"name": name, @"mtime": mtime}];
        }
    }
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"mtime"] compare:a[@"mtime"]];
    }];
    return files;
}

NSString *LiushWiFiStrongestCollectCrashReports(void) {
    @autoreleasepool {
        NSArray<NSDictionary *> *files = LiushWiFiStrongestCrashFileList();
        if (files.count == 0) return @"";

        NSMutableString *out = [NSMutableString string];
        [out appendFormat:@"找到 %lu 份 .ips（全量摘要），路径：%@\n\n",
            (unsigned long)files.count, LiushWiFiStrongestCrashDirPath()];
        for (NSUInteger i = 0; i < files.count; i++) {
            NSDictionary *f = files[i];
            NSString *raw = [NSString stringWithContentsOfFile:f[@"path"]
                                                      encoding:NSUTF8StringEncoding error:NULL];
            [out appendFormat:@"―――― [%lu] %@ ――――\n%@\n",
                (unsigned long)(i + 1), f[@"name"], liush_wifistrongest_crashSummary(raw)];
        }
        // v5.3.6：全文优先挑最相关的——SpringBoard / WiFiFWTrap（安全模式与 WiFi 事故主角），
        // 一份都没有才退回时间最新的那份。
        NSDictionary *fullFile = nil;
        for (NSDictionary *f in files) {
            NSString *name = f[@"name"];
            if ([name hasPrefix:@"SpringBoard"] || [name hasPrefix:@"WiFiFWTrap"]) { fullFile = f; break; }
        }
        if (!fullFile) fullFile = files.firstObject;
        NSString *full = [NSString stringWithContentsOfFile:fullFile[@"path"]
                                                   encoding:NSUTF8StringEncoding error:NULL];
        if (full.length > 120000) full = [full substringToIndex:120000];
        [out appendFormat:@"\n===== 重点全文（SpringBoard/WiFi 优先）：%@ =====\n%@",
            fullFile[@"name"], full ?: @"（读取失败）"];
        return out;
    }
}

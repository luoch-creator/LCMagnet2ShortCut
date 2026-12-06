// LCMagnet2ShortCut v11 — LiveContainer guest tweak
//
// 唯一功能：截获 guest 应用写入剪贴板的磁力链接（magnet: 前缀），
// 在剪贴板写入完成后自动触发捷径（默认名「115离线下载」），
// 磁力全文作为文本输入传入捷径。
//
// 纯 Objective-C 手动 swizzle，不依赖 Theos/Logos，普通 clang 即可编译。
//
// 配置（开关式，改 plist 即生效，无需重新编译；重启 LiveContainer 后生效）：
// 与本 dylib 同目录放置 LCMagnet2ShortCut.plist：
//   ClipboardShortcutName = "115离线下载"   [开关] 触发的捷径名（想换捷径就改这里）
//   ClipboardPrefixes     = ["magnet:"]     [开关] 触发前缀（改成别的协议也能触发）
//   Logging               = true            [开关] 文件日志（默认关，排查问题时打开）
// 三个键都不放 = 全部用默认值。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#pragma mark - 前置声明

static NSInteger SCSwizzleLog(Class cls, SEL sel, IMP newImp, IMP *origOut);
static void SCWriteLog(NSString *msg);
static void SCPatchPasteboardClass(Class cls);

#pragma mark - 配置

static NSString *SCDylibDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((void *)&SCPatchPasteboardClass, &info) && info.dli_fname) {
            dir = [@(info.dli_fname) stringByDeletingLastPathComponent];
        }
    });
    return dir;
}

static NSDictionary *SCConfig(void) {
    static NSDictionary *config;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [SCDylibDir() stringByAppendingPathComponent:@"LCMagnet2ShortCut.plist"];
        NSDictionary *d = nil;
        if (path) {
            d = [NSDictionary dictionaryWithContentsOfFile:path];
        }
        if (!d) {
            d = @{};
        }
        config = d;
    });
    return config;
}

static NSString *SCClipboardShortcutName(void) {
    NSString *n = SCConfig()[@"ClipboardShortcutName"];
    return [n length] ? n : @"115离线下载";
}

static NSArray<NSString *> *SCClipboardPrefixes(void) {
    NSArray *arr = SCConfig()[@"ClipboardPrefixes"];
    if (![arr isKindOfClass:[NSArray class]]) {
        arr = @[ @"magnet:" ];
    }
    return arr;
}

#pragma mark - 日志（默认关闭；plist 设 Logging=true 后写入 dylib 同目录 LCMagnet2ShortCut.log）

static void SCWriteLog(NSString *msg) {
    static BOOL enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNumber *n = SCConfig()[@"Logging"];
        enabled = n ? [n boolValue] : NO;
    });
    if (!enabled) {
        return;
    }
    static NSString *logPath;
    static dispatch_once_t pathOnce;
    dispatch_once(&pathOnce, ^{
        NSString *dir = SCDylibDir();
        if (dir) {
            logPath = [dir stringByAppendingPathComponent:@"LCMagnet2ShortCut.log"];
        }
    });
    if (!logPath) {
        return;
    }
    static NSDateFormatter *fmt;
    static dispatch_once_t fmtOnce;
    dispatch_once(&fmtOnce, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"MM-dd HH:mm:ss.SSS";
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [fmt stringFromDate:[NSDate date]], msg];
    NSFileManager *fm = [NSFileManager defaultManager];
    unsigned long long size = 0;
    NSDictionary *attr = [fm attributesOfItemAtPath:logPath error:nil];
    if (attr) {
        size = [attr fileSize];
    }
    if (size > 65536) {
        [line writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (!fh) {
        [line writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

#pragma mark - 捷径触发

// 只允许 RFC 3986 query 里的 unreserved 字符，其余全部转义。
// 系统自带的 URLQueryAllowedCharacterSet 会放过 "&" 和 "="，会把我们的参数撑破。
static NSString *SCEncode(NSString *s) {
    static NSCharacterSet *safe;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *cs = [[NSMutableCharacterSet alloc] init];
        [cs addCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                  "abcdefghijklmnopqrstuvwxyz"
                                  "0123456789-._~"];
        safe = cs;
    });
    return [s stringByAddingPercentEncodingWithAllowedCharacters:safe];
}

static void SCRunShortcutTextName(NSString *text, NSString *name, NSString *via) {
    SCWriteLog([NSString stringWithFormat:@"拦截(%@|%@) → 捷径「%@」", via, text, name]);
    NSString *s = [NSString stringWithFormat:
                   @"shortcuts://run-shortcut?name=%@&input=text&text=%@",
                   SCEncode(name), SCEncode(text ?: @"")];
    NSURL *sc = [NSURL URLWithString:s];
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:sc options:@{} completionHandler:^(BOOL ok) {
            if (!ok) {
                SCWriteLog([NSString stringWithFormat:@"shortcuts:// 打开失败（捷径「%@」存在吗？）", name]);
            }
        }];
    });
}

#pragma mark - 剪贴板拦截

static void SCWatchPasteboardString(NSString *str) {
    if (![str isKindOfClass:[NSString class]] || ![str length]) {
        return;
    }
    for (NSString *prefix in SCClipboardPrefixes()) {
        if ([str hasPrefix:prefix]) {
            SCRunShortcutTextName(str, SCClipboardShortcutName(), @"剪贴板");
            return;
        }
    }
}

static void (*orig_pb_setString)(id, SEL, NSString *);
static void hook_pb_setString(id self, SEL _cmd, NSString *str) {
    orig_pb_setString(self, _cmd, str);  // 先确保剪贴板真正写入完成
    SCWatchPasteboardString(str);
}

static void (*orig_pb_setValue)(id, SEL, id, NSString *);
static void hook_pb_setValue(id self, SEL _cmd, id value, NSString *type) {
    orig_pb_setValue(self, _cmd, value, type);
    if ([value isKindOfClass:[NSString class]]) {
        SCWatchPasteboardString(value);
    }
}

static void SCWatchPasteboardData(NSData *data, NSString *type) {
    if (![data isKindOfClass:[NSData class]] || ![data length]) {
        return;
    }
    NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (str) {
        SCWatchPasteboardString(str);
    } else {
        SCWriteLog([NSString stringWithFormat:@"剪贴板写入(二进制,%@,%lu字节)", type, (unsigned long)data.length]);
    }
}

static void (*orig_pb_setData)(id, SEL, NSData *, NSString *);
static void hook_pb_setData(id self, SEL _cmd, NSData *data, NSString *type) {
    orig_pb_setData(self, _cmd, data, type);
    SCWatchPasteboardData(data, type);
}

static void (*orig_pb_setItems)(id, SEL, NSArray *);
static void hook_pb_setItems(id self, SEL _cmd, NSArray *items) {
    orig_pb_setItems(self, _cmd, items);
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        for (id v in item.allValues) {
            if ([v isKindOfClass:[NSString class]]) {
                SCWatchPasteboardString(v);
            } else if ([v isKindOfClass:[NSData class]]) {
                SCWatchPasteboardData(v, @"setItems");
            }
        }
    }
}

static void (*orig_pb_setObjects)(id, SEL, NSArray *);
static void hook_pb_setObjects(id self, SEL _cmd, NSArray *objects) {
    orig_pb_setObjects(self, _cmd, objects);
    for (id v in objects) {
        if ([v isKindOfClass:[NSString class]]) {
            SCWatchPasteboardString(v);
        }
    }
}

#pragma mark - 补丁机制

static NSMutableDictionary *SCPBPatchedClasses;
static NSLock *SCPBLock;

static BOOL SCIsOwnHookIMP(IMP imp) {
    return imp == (IMP)hook_pb_setString || imp == (IMP)hook_pb_setValue ||
           imp == (IMP)hook_pb_setData || imp == (IMP)hook_pb_setItems ||
           imp == (IMP)hook_pb_setObjects;
}

static NSInteger SCSwizzleLog(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        SCWriteLog([NSString stringWithFormat:@"类 %@ 无方法 %@（跳过）",
                    NSStringFromClass(cls), NSStringFromSelector(sel)]);
        return 0;
    }
    IMP cur = method_getImplementation(m);
    if (SCIsOwnHookIMP(cur)) {
        // 继承自已补丁的父类：再补会造出 hook→hook 自调用死循环
        SCWriteLog([NSString stringWithFormat:@"类 %@ 的 %@ 继承自已补丁父类（跳过防递归）",
                    NSStringFromClass(cls), NSStringFromSelector(sel)]);
        return 0;
    }
    *origOut = cur;
    method_setImplementation(m, newImp);
    return 1;
}

static void SCPatchPasteboardClass(Class cls) {
    if (!cls) {
        return;
    }
    NSString *key = NSStringFromClass(cls);
    [SCPBLock lock];
    BOOL already = ([SCPBPatchedClasses objectForKey:key] != nil);
    if (!already) {
        [SCPBPatchedClasses setObject:@YES forKey:key];
    }
    [SCPBLock unlock];
    if (already) {
        return;
    }
    NSInteger n = 0;
    n += SCSwizzleLog(cls, @selector(setString:), (IMP)hook_pb_setString, (IMP *)&orig_pb_setString);
    n += SCSwizzleLog(cls, @selector(setValue:forPasteboardType:), (IMP)hook_pb_setValue, (IMP *)&orig_pb_setValue);
    n += SCSwizzleLog(cls, @selector(setData:forPasteboardType:), (IMP)hook_pb_setData, (IMP *)&orig_pb_setData);
    n += SCSwizzleLog(cls, @selector(setItems:), (IMP)hook_pb_setItems, (IMP *)&orig_pb_setItems);
    n += SCSwizzleLog(cls, @selector(setObjects:), (IMP)hook_pb_setObjects, (IMP *)&orig_pb_setObjects);
    SCWriteLog([NSString stringWithFormat:@"剪贴板补丁 %@：命中 %ld/5 个 setter", key, (long)n]);
}

static dispatch_once_t sSCPBOnce;
static void SCPatchPasteboardClassOnce(Class cls) {
    dispatch_once(&sSCPBOnce, ^{
        SCPatchPasteboardClass(cls);
        SCWriteLog([NSString stringWithFormat:@"剪贴板实际类=%@",
                    cls ? NSStringFromClass(cls) : @"(nil)"]);
    });
}

__attribute__((constructor))
static void SCInit(void) {
    SCPBPatchedClasses = [NSMutableDictionary dictionary];
    SCPBLock = [[NSLock alloc] init];
    dispatch_async(dispatch_get_main_queue(), ^{
        // 系统可能返回 UIPasteboard 私有子类实例（子类重写 setter 时父类钩子
        // 失效），所以两处都补：类本身 + generalPasteboard 返回的真实实例类。
        // 防递归保护会让继承路径自动跳过。
        SCPatchPasteboardClass([UIPasteboard class]);
        Method mGP = class_getClassMethod([UIPasteboard class], @selector(generalPasteboard));
        if (mGP) {
            IMP origGP = method_getImplementation(mGP);
            method_setImplementation(mGP, imp_implementationWithBlock(^id(id selfCls) {
                id inst = ((id(*)(id, SEL))origGP)(selfCls, @selector(generalPasteboard));
                SCPatchPasteboardClassOnce(object_getClass(inst));
                return inst;
            }));
        }
        SCWriteLog([NSString stringWithFormat:@"已挂载 v11：捷径=「%@」前缀=%@",
                    SCClipboardShortcutName(), SCClipboardPrefixes()]);
    });
}

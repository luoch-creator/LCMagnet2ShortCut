// PakToShortcuts — LiveContainer guest tweak
// 拦截 guest 应用发出的 openURL 调用，命中规则的改写为
// shortcuts://run-shortcut 唤起系统捷径，原始链接作为文本输入传入。
//
// 纯 Objective-C 手动 swizzle，不依赖 Theos/Logos，普通 clang 即可编译。
// 拦截点：UIApplication openURL、WKWebView 导航、SFSafariViewController、
// UIPasteboard 写入（默认磁力 magnet: 开头的剪贴板内容会直接触发捷径）。
// 配置（可选）：与本 dylib 同目录放置 PakToShortcuts.plist：
//   ShortcutName = "PikPak中转"
//   Rules = [ { Scheme = "pikpak" }, { Scheme = "https"; HostSuffix = "mypikpak.com" } ]
//   ClipboardPrefixes = ["magnet:"]     剪贴板触发前缀
//   ObserveAll = true                    观察模式（记录全部流量）
// 规则字段：Scheme（必填）、HostSuffix / PathPrefix（可选）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <SafariServices/SafariServices.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#pragma mark - 前置声明

static NSInteger SCSwizzleLog(Class cls, SEL sel, IMP newImp, IMP *origOut);
static void SCWriteLog(NSString *msg);
static void SCWVPatchPasteboardClass(Class cls);

#pragma mark - 配置

static NSString *SCDefaultShortcutName(void) {
    return @"PikPak中转";
}

static NSArray<NSDictionary *> *SCDefaultRules(void) {
    return @[ @{ @"Scheme": @"pikpak" },
              @{ @"Scheme": @"https", @"HostSuffix": @"mypikpak.com" } ];
}

static NSString *SCDylibDir(void) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((void *)&SCDylibDir, &info) && info.dli_fname) {
            dir = [@(info.dli_fname) stringByDeletingLastPathComponent];
        }
    });
    return dir;
}

static NSDictionary *SCConfig(void) {
    static NSDictionary *config;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [SCDylibDir() stringByAppendingPathComponent:@"PakToShortcuts.plist"];
        NSDictionary *d = nil;
        if (path) {
            d = [NSDictionary dictionaryWithContentsOfFile:path];
        }
        if (!d) {
            d = @{ @"ShortcutName": SCDefaultShortcutName(),
                   @"Rules": SCDefaultRules() };
        }
        config = d;
    });
    return config;
}

static BOOL SCObserveAll(void) {
    NSNumber *n = SCConfig()[@"ObserveAll"];
    return n ? [n boolValue] : YES;  // 诊断期默认记录全部流量，稳定后可关
}

static NSString *SCShortcutName(void) {
    NSString *n = SCConfig()[@"ShortcutName"];
    return [n length] ? n : SCDefaultShortcutName();
}

static NSArray<NSDictionary *> *SCRules(void) {
    NSArray *arr = SCConfig()[@"Rules"];
    if (![arr isKindOfClass:[NSArray class]] || ![arr count]) {
        arr = SCDefaultRules();
    }
    return arr;
}

static BOOL SCRuleMatches(NSDictionary *rule, NSURL *url, NSString **why) {
    NSString *scheme = rule[@"Scheme"];
    if (![scheme isKindOfClass:[NSString class]] || ![scheme length]) {
        return NO;
    }
    if (![url.scheme.lowercaseString isEqualToString:scheme.lowercaseString]) {
        return NO;
    }
    NSString *suffix = rule[@"HostSuffix"];
    if ([suffix isKindOfClass:[NSString class]] && [suffix length]) {
        NSString *host = url.host.lowercaseString ?: @"";
        if (![host hasSuffix:suffix.lowercaseString]) {
            return NO;
        }
    }
    NSString *prefix = rule[@"PathPrefix"];
    if ([prefix isKindOfClass:[NSString class]] && [prefix length]) {
        NSString *p = url.path.lowercaseString ?: @"";
        if (![p hasPrefix:prefix.lowercaseString]) {
            return NO;
        }
    }
    if (why) {
        *why = scheme;
    }
    return YES;
}

static BOOL SCShouldIntercept(NSURL *url, NSString **why) {
    if (!url) {
        return NO;
    }
    for (NSDictionary *rule in SCRules()) {
        if ([rule isKindOfClass:[NSDictionary class]] && SCRuleMatches(rule, url, why)) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - 日志（系统日志会脱敏动态串，故同时写文件；LC 开了文件共享，访达可取）

static void SCWriteLog(NSString *msg) {
    NSLog(@"[PakToShortcuts] %@", msg);
    static NSString *logPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = SCDylibDir();
        if (dir) {
            logPath = [dir stringByAppendingPathComponent:@"PakToShortcuts.log"];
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
        // 超限直接重写，避免无限增长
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

#pragma mark - URL 构造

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

static NSURL *SCShortcutURLForText(NSString *text);

static NSURL *SCShortcutURLFor(NSURL *original) {
    return SCShortcutURLForText(original.absoluteString ?: @"");
}

static NSURL *SCShortcutURLForText(NSString *text) {
    NSString *link = SCEncode(text ?: @"");
    NSString *name = SCEncode(SCShortcutName());
    NSString *s = [NSString stringWithFormat:
                   @"shortcuts://run-shortcut?name=%@&input=text&text=%@",
                   name, link];
    return [NSURL URLWithString:s];
}

static NSURL *SCShortcutURLForTextName(NSString *text, NSString *name) {
    NSString *link = SCEncode(text ?: @"");
    NSString *s = [NSString stringWithFormat:
                   @"shortcuts://run-shortcut?name=%@&input=text&text=%@",
                   SCEncode(name), link];
    return [NSURL URLWithString:s];
}

static void SCRunShortcutTextName(NSString *text, NSString *name, NSString *via) {
    SCWriteLog([NSString stringWithFormat:@"拦截(%@|%@) → 捷径「%@」", via, text, name]);
    NSURL *sc = SCShortcutURLForTextName(text, name);
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:sc options:@{} completionHandler:^(BOOL ok) {
            if (!ok) {
                SCWriteLog([NSString stringWithFormat:@"shortcuts:// 打开失败（捷径「%@」存在吗？）", name]);
            }
        }];
    });
}

static void SCRunShortcutText(NSString *text, NSString *via) {
    SCRunShortcutTextName(text, SCShortcutName(), via);
}

#pragma mark - 剪贴板拦截（应用的"复制磁力"走 UIPasteboard，不经 openURL）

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

static void SCWatchPasteboardString(NSString *str) {
    if (![str isKindOfClass:[NSString class]] || ![str length]) {
        return;
    }
    BOOL hit = NO;
    for (NSString *prefix in SCClipboardPrefixes()) {
        if ([str hasPrefix:prefix]) {
            hit = YES;
            break;
        }
    }
    if (hit) {
        SCRunShortcutTextName(str, SCClipboardShortcutName(), @"剪贴板");
    } else if (SCObserveAll()) {
        SCWriteLog([NSString stringWithFormat:@"观察 剪贴板写入(%lu字符) %@",
                    (unsigned long)str.length,
                    [str length] > 120 ? [str substringToIndex:120] : str]);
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
    } else if (SCObserveAll()) {
        SCWriteLog([NSString stringWithFormat:@"观察 剪贴板写入(对象,%@)", type]);
    }
}

static void SCWatchPasteboardData(NSData *data, NSString *type) {
    if (![data isKindOfClass:[NSData class]] || ![data length]) {
        return;
    }
    NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (str) {
        if (SCObserveAll()) {
            SCWriteLog([NSString stringWithFormat:@"观察 剪贴板写入(数据,%@)", type]);
        }
        SCWatchPasteboardString(str);
    } else if (SCObserveAll()) {
        SCWriteLog([NSString stringWithFormat:@"观察 剪贴板写入(二进制,%@,%lu字节)", type, (unsigned long)data.length]);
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

static NSMutableDictionary *SCPBPatchedClasses;
static NSLock *SCPBLock;

static dispatch_once_t sSCPBOnce;
static void SCWVPatchPasteboardClassOnce(Class cls) {
    dispatch_once(&sSCPBOnce, ^{
        SCWVPatchPasteboardClass(cls);
        SCWriteLog([NSString stringWithFormat:@"剪贴板实际类=%@",
                    cls ? NSStringFromClass(cls) : @"(nil)"]);
    });
}

static void SCWVPatchPasteboardClass(Class cls) {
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

#pragma mark - Hook

static void (*orig_openURL_options_completion)(id, SEL, NSURL *, NSDictionary *, void (^)(BOOL));

static void hook_openURL_options_completion(id self, SEL _cmd, NSURL *url,
                                            NSDictionary *options, void (^completion)(BOOL)) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCWriteLog([NSString stringWithFormat:@"拦截openURL(%@) %@ → 捷径「%@」", why, url, SCShortcutName()]);
        url = SCShortcutURLFor(url);
    } else if (url && SCObserveAll()) {
        SCWriteLog([NSString stringWithFormat:@"观察 openURL(%@) %@", url.scheme, url]);
    }
    orig_openURL_options_completion(self, _cmd, url, options, completion);
}

static BOOL (*orig_openURL_legacy)(id, SEL, NSURL *);

static BOOL hook_openURL_legacy(id self, SEL _cmd, NSURL *url) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCWriteLog([NSString stringWithFormat:@"拦截openURL(%@,旧接口) %@ → 捷径「%@」", why, url, SCShortcutName()]);
        url = SCShortcutURLFor(url);
    } else if (url && SCObserveAll()) {
        SCWriteLog([NSString stringWithFormat:@"观察 openURL(%@,旧接口) %@", url.scheme, url]);
    }
    return orig_openURL_legacy(self, _cmd, url);
}

static BOOL (*orig_canOpenURL)(id, SEL, NSURL *);

static BOOL hook_canOpenURL(id self, SEL _cmd, NSURL *url) {
    NSString *why = nil;
    // guest 没法声明 LSApplicationQueriesSchemes，应用若先探测 canOpenURL
    // 会拿到 NO 而不发起跳转；这里对命中规则的 URL 恒返回 YES。
    if (url && SCShouldIntercept(url, &why)) {
        return YES;
    }
    return orig_canOpenURL(self, _cmd, url);
}

#pragma mark - WKWebView 内置浏览器拦截

// 应用常把外链放进内置 WKWebView（不走系统 openURL）。WKWebView 的每一次
// 导航（含用户点链接）都会先问 WKNavigationDelegate 的 decidePolicyFor，
// 对 delegate 的类打补丁即可在源头拦截。delegate 类各异，按类惰性补丁一次。

static void (*orig_wv_setDelegate)(id, SEL, id);

static NSMutableDictionary *SCWVPatchedClasses;
static NSLock *SCWVLock;

static void SCWVDecideOld(id self, SEL _cmd, WKWebView *webView,
                          WKNavigationAction *nav, void (^decisionHandler)(WKNavigationActionPolicy));
static void SCWVDecideNew(id self, SEL _cmd, WKWebView *webView,
                          WKNavigationAction *nav, WKWebpagePreferences *prefs, id userInfo,
                          void (^decisionHandler)(WKNavigationActionPolicy, WKWebpagePreferences *));
static void SCRunShortcut(NSURL *original, NSString *via);
static void SCWVPatchClass(Class cls);

#pragma mark - SFSafariViewController 拦截（应用用系统内置浏览器壳打开外链）

static NSURL *SCBlankPageURL(void) {
    static NSURL *u;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ u = [NSURL URLWithString:@"https://127.0.0.1/"]; });
    return u;
}

static NSURL *(*orig_svc_initWithURL)(id, SEL, NSURL *);
static id hook_svc_initWithURL(id self, SEL _cmd, NSURL *url) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCRunShortcut(url, [NSString stringWithFormat:@"SFSafariVC(%@)", why]);
        // 不能返回类型不同的对象（present 机构会 segfault），也不能传 about:blank
        // （SFSVC 抛 NSException）。用原始 init 创建真 SFSVC，但 URL 指向必然
        // 加载失败的地址，页内只是「无法打开页面」提示。
        SCWriteLog(@"SFSVC 已改写为无害空页");
        return orig_svc_initWithURL(self, _cmd, SCBlankPageURL());
    }
    return orig_svc_initWithURL(self, _cmd, url);
}

static id (*orig_svc_initWithConfigURL)(id, SEL, id, NSURL *);
static id hook_svc_initWithConfigURL(id self, SEL _cmd, id configuration, NSURL *url) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCRunShortcut(url, [NSString stringWithFormat:@"SFSafariVC+cfg(%@)", why]);
        SCWriteLog(@"SFSVC 已改写为无害空页");
        return orig_svc_initWithURL(self, _cmd, SCBlankPageURL());
    }
    return orig_svc_initWithConfigURL(self, _cmd, configuration, url);
}

static void SCRunShortcut(NSURL *original, NSString *via) {
    SCWriteLog([NSString stringWithFormat:@"拦截(%@|%@) → 捷径「%@」", via, original, SCShortcutName()]);
    NSURL *sc = SCShortcutURLFor(original);
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:sc options:@{} completionHandler:^(BOOL ok) {
            if (!ok) {
                SCWriteLog(@"shortcuts:// 打开失败（捷径「PikPak中转」存在吗？）");
            }
        }];
    });
}

// Compose/KMP 类框架会为每个 webview 实例动态生成新的 delegate 类
// （类名带数字后缀），所以原始 IMP 必须按类各自保存，不能用单个静态变量。
static NSDictionary *SCWVRecordForClass(Class cls) {
    while (cls) {
        NSDictionary *rec = [SCWVPatchedClasses objectForKey:NSStringFromClass(cls)];
        if (rec) {
            return rec;
        }
        cls = class_getSuperclass(cls);
    }
    return nil;
}

static void SCWVPatchClass(Class cls) {
    if (!cls) {
        return;
    }
    NSString *key = NSStringFromClass(cls);
    [SCWVLock lock];
    BOOL already = ([SCWVPatchedClasses objectForKey:key] != nil);
    if (!already) {
        [SCWVPatchedClasses setObject:[NSDictionary dictionary] forKey:key];
    }
    [SCWVLock unlock];
    if (already) {
        return;
    }

    NSMutableDictionary *rec = [NSMutableDictionary dictionary];
    Method m;
    m = class_getInstanceMethod(cls, @selector(webView:decidePolicyForNavigationAction:decisionHandler:));
    if (m) {
        [rec setObject:[NSValue valueWithPointer:(void *)method_getImplementation(m)]
                forKey:@"old"];
        method_setImplementation(m, (IMP)SCWVDecideOld);
        SCWriteLog(@"已补丁 delegate(老签名)");
    }
    m = class_getInstanceMethod(cls, @selector(webView:decidePolicyFor:preferences:userInfo:decisionHandler:));
    if (m) {
        [rec setObject:[NSValue valueWithPointer:(void *)method_getImplementation(m)]
                forKey:@"new"];
        method_setImplementation(m, (IMP)SCWVDecideNew);
        SCWriteLog(@"已补丁 delegate(新签名)");
    }
    [SCWVLock lock];
    [SCWVPatchedClasses setObject:rec forKey:key];
    [SCWVLock unlock];
    if (!rec.count) {
        SCWriteLog([NSString stringWithFormat:@"delegate 类=%@ 未实现 decidePolicyFor（跳过）", key]);
    } else {
        SCWriteLog([NSString stringWithFormat:@"WKNavigationDelegate 类=%@ 已补丁", key]);
    }
}

static void SCWVDecideOld(id self, SEL _cmd, WKWebView *webView,
                          WKNavigationAction *nav, void (^decisionHandler)(WKNavigationActionPolicy)) {
    NSDictionary *rec = SCWVRecordForClass(object_getClass(self));
    void (*orig)(id, SEL, WKWebView *, WKNavigationAction *, void (^)(WKNavigationActionPolicy)) =
        rec ? (void (*)(id, SEL, WKWebView *, WKNavigationAction *, void (^)(WKNavigationActionPolicy)))[[rec objectForKey:@"old"] pointerValue] : NULL;
    NSURL *url = nav.request.URL;
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCRunShortcut(url, why);
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    if (url && SCObserveAll() && nav.targetFrame.isMainFrame) {
        NSData *body = nav.request.HTTPBody;
        SCWriteLog([NSString stringWithFormat:@"观察 web导航(类型%ld,%@) %@%@",
                   (long)nav.navigationType,
                   nav.targetFrame.isMainFrame ? @"主" : @"子", url,
                   body ? [NSString stringWithFormat:@" [POST body %lu 字节]", (unsigned long)body.length] : @""]);
    }
    if (orig) {
        orig(self, _cmd, webView, nav, decisionHandler);
    } else {
        decisionHandler(WKNavigationActionPolicyAllow);
    }
}

static void SCWVDecideNew(id self, SEL _cmd, WKWebView *webView,
                          WKNavigationAction *nav, WKWebpagePreferences *prefs, id userInfo,
                          void (^decisionHandler)(WKNavigationActionPolicy, WKWebpagePreferences *)) {
    NSDictionary *rec = SCWVRecordForClass(object_getClass(self));
    void (*orig)(id, SEL, WKWebView *, WKNavigationAction *, WKWebpagePreferences *, id, void (^)(WKNavigationActionPolicy, WKWebpagePreferences *)) =
        rec ? (void (*)(id, SEL, WKWebView *, WKNavigationAction *, WKWebpagePreferences *, id, void (^)(WKNavigationActionPolicy, WKWebpagePreferences *)))[[rec objectForKey:@"new"] pointerValue] : NULL;
    NSURL *url = nav.request.URL;
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        SCRunShortcut(url, why);
        decisionHandler(WKNavigationActionPolicyCancel, prefs ?: [[WKWebpagePreferences alloc] init]);
        return;
    }
    if (url && SCObserveAll() && nav.targetFrame.isMainFrame) {
        SCWriteLog([NSString stringWithFormat:@"观察 web导航(%@,%@) %@",
                    @(nav.navigationType), nav.targetFrame.isMainFrame ? @"主" : @"子", url]);
    }
    if (orig) {
        orig(self, _cmd, webView, nav, prefs, userInfo, decisionHandler);
    } else {
        decisionHandler(WKNavigationActionPolicyAllow, prefs ?: [[WKWebpagePreferences alloc] init]);
    }
}

static void hook_wv_setNavigationDelegate(id self, SEL _cmd, id delegate) {
    orig_wv_setDelegate(self, _cmd, delegate);
    SCWriteLog([NSString stringWithFormat:@"setNavigationDelegate: %@",
                delegate ? NSStringFromClass([delegate class]) : @"(nil)"]);
    dispatch_async(dispatch_get_main_queue(), ^{
        SCWVPatchClass([delegate class]);
    });
}

// 应用的 delegate 可能在我们初始化之前就已设好（早于 constructor 的异步块）。
// 每次网页加载动作发生时再补一次丁，兜住这种时序。
static long (*orig_wv_loadRequest)(id, SEL, NSURLRequest *);
static long hook_wv_loadRequest(id self, SEL _cmd, NSURLRequest *request) {
    SCWVPatchClass([[(WKWebView *)self navigationDelegate] class]);
    return orig_wv_loadRequest(self, _cmd, request);
}

static long (*orig_wv_loadData)(id, SEL, NSData *, NSString *, NSString *, NSURL *);
static long hook_wv_loadData(id self, SEL _cmd, NSData *data, NSString *mime,
                             NSString *enc, NSURL *base) {
    SCWVPatchClass([[(WKWebView *)self navigationDelegate] class]);
    return orig_wv_loadData(self, _cmd, data, mime, enc, base);
}

static BOOL SCIsOwnHookIMP(IMP imp) {
    return imp == (IMP)hook_pb_setString || imp == (IMP)hook_pb_setValue ||
           imp == (IMP)hook_pb_setData || imp == (IMP)hook_pb_setItems ||
           imp == (IMP)hook_pb_setObjects || imp == (IMP)hook_wv_setNavigationDelegate ||
           imp == (IMP)hook_wv_loadRequest || imp == (IMP)hook_wv_loadData ||
           imp == (IMP)hook_openURL_options_completion || imp == (IMP)hook_openURL_legacy ||
           imp == (IMP)hook_canOpenURL || imp == (IMP)SCWVDecideOld ||
           imp == (IMP)SCWVDecideNew || imp == (IMP)hook_svc_initWithURL ||
           imp == (IMP)hook_svc_initWithConfigURL;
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

static void SCSwizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        NSLog(@"[PakToShortcuts] 未找到方法 %@（iOS 版本差异？跳过）",
              NSStringFromSelector(sel));
        return;
    }
    *origOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

__attribute__((constructor))
static void SCInit(void) {
    SCWVPatchedClasses = [NSMutableDictionary dictionary];
    SCWVLock = [[NSLock alloc] init];
    SCPBPatchedClasses = [NSMutableDictionary dictionary];
    SCPBLock = [[NSLock alloc] init];
    dispatch_async(dispatch_get_main_queue(), ^{
        Class cls = [UIApplication class];
        SCSwizzle(cls, @selector(openURL:options:completionHandler:),
                  (IMP)hook_openURL_options_completion,
                  (IMP *)&orig_openURL_options_completion);
        SCSwizzle(cls, @selector(openURL:),
                  (IMP)hook_openURL_legacy,
                  (IMP *)&orig_openURL_legacy);
        SCSwizzle(cls, @selector(canOpenURL:),
                  (IMP)hook_canOpenURL,
                  (IMP *)&orig_canOpenURL);

        Class wv = [WKWebView class];
        Method mSet = class_getInstanceMethod(wv, @selector(setNavigationDelegate:));
        if (mSet) {
            orig_wv_setDelegate = (void (*)(id, SEL, id))method_getImplementation(mSet);
            method_setImplementation(mSet, (IMP)hook_wv_setNavigationDelegate);
        } else {
            SCWriteLog(@"未找到 WKWebView setNavigationDelegate:（WebKit 版本差异？）");
        }
        SCSwizzle(wv, @selector(loadRequest:),
                  (IMP)hook_wv_loadRequest, (IMP *)&orig_wv_loadRequest);
        SCSwizzle(wv, @selector(loadData:MIMEType:characterEncodingName:baseURL:),
                  (IMP)hook_wv_loadData, (IMP *)&orig_wv_loadData);

        SCWVPatchPasteboardClass([UIPasteboard class]);
        // 系统可能返回 UIPasteboard 私有子类实例（子类重写 setter 时父类钩子失效），
        // 挂住 generalPasteboard 取到真实实例后再按实际类补一次丁。
        Class pb = [UIPasteboard class];
        Method mGP = class_getClassMethod(pb, @selector(generalPasteboard));
        if (mGP) {
            IMP origGP = method_getImplementation(mGP);
            method_setImplementation(mGP, imp_implementationWithBlock(^id(id selfCls) {
                id inst = ((id(*)(id, SEL))origGP)(selfCls, @selector(generalPasteboard));
                SCWVPatchPasteboardClassOnce(object_getClass(inst));
                return inst;
            }));
        }

        Class svc = objc_lookUpClass("SFSafariViewController");
        if (svc) {
            SCSwizzle(svc, @selector(initWithURL:),
                      (IMP)hook_svc_initWithURL, (IMP *)&orig_svc_initWithURL);
            SCSwizzle(svc, @selector(initWithConfiguration:URL:),
                      (IMP)hook_svc_initWithConfigURL, (IMP *)&orig_svc_initWithConfigURL);
            SCWriteLog(@"SFSafariViewController 钩子已装");
        } else {
            SCWriteLog(@"SFSafariViewController 类不存在（此环境无 SafariServices）");
        }
        SCWriteLog([NSString stringWithFormat:@"已挂载 v9：捷径=「%@」剪贴板捷径=「%@」规则数=%@",
                    SCShortcutName(), SCClipboardShortcutName(), @(SCRules().count)]);
    });
}

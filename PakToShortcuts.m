// PakToShortcuts — LiveContainer guest tweak
// 拦截 guest 应用发出的 openURL 调用，命中规则的改写为
// shortcuts://run-shortcut 唤起系统捷径，原始链接作为文本输入传入。
//
// 纯 Objective-C 手动 swizzle，不依赖 Theos/Logos，普通 clang 即可编译。
// 配置（可选）：与本 dylib 同目录放置 PakToShortcuts.plist：
//   ShortcutName = "PikPak中转"
//   Rules = [ { Scheme = "pikpak" },
//             { Scheme = "https"; HostSuffix = "mypikpak.com" } ]
// 规则字段：Scheme（必填）、HostSuffix / PathPrefix（可选，同时命中才算拦截）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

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

static NSURL *SCShortcutURLFor(NSURL *original) {
    NSString *link = SCEncode(original.absoluteString ?: @"");
    NSString *name = SCEncode(SCShortcutName());
    NSString *s = [NSString stringWithFormat:
                   @"shortcuts://run-shortcut?name=%@&input=text&text=%@",
                   name, link];
    return [NSURL URLWithString:s];
}

#pragma mark - Hook

static void (*orig_openURL_options_completion)(id, SEL, NSURL *, NSDictionary *, void (^)(BOOL));

static void hook_openURL_options_completion(id self, SEL _cmd, NSURL *url,
                                            NSDictionary *options, void (^completion)(BOOL)) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        NSLog(@"[PakToShortcuts] 拦截(%@) %@ → 转发捷径「%@」", why, url, SCShortcutName());
        url = SCShortcutURLFor(url);
    }
    orig_openURL_options_completion(self, _cmd, url, options, completion);
}

static BOOL (*orig_openURL_legacy)(id, SEL, NSURL *);

static BOOL hook_openURL_legacy(id self, SEL _cmd, NSURL *url) {
    NSString *why = nil;
    if (url && SCShouldIntercept(url, &why)) {
        NSLog(@"[PakToShortcuts] 拦截(%@,旧接口) %@ → 转发捷径「%@」", why, url, SCShortcutName());
        url = SCShortcutURLFor(url);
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
        NSLog(@"[PakToShortcuts] 已挂载：捷径=「%@」规则数=%@", SCShortcutName(),
              @(SCRules().count));
    });
}

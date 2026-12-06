// PakToShortcuts — LiveContainer guest tweak
// 拦截 guest 应用发出的指定 scheme 的 openURL 调用（默认 pikpak://），
// 改写为 shortcuts://run-shortcut 唤起系统捷径，原始链接作为文本输入传入。
//
// 纯 Objective-C 手动 swizzle，不依赖 Theos/Logos，普通 clang 即可编译。
// 配置（可选）：与本 dylib 同目录放置 PakToShortcuts.plist：
//   ShortcutName = "PikPak中转"      （捷径名，需要 URL 编码安全字符除外）
//   Schemes      = ["pikpak"]        （要拦截的 scheme，大小写不敏感，不含 "://"）

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#pragma mark - 配置

static NSString *SCDefaultShortcutName(void) {
    return @"PikPak中转";
}

static NSArray<NSString *> *SCDefaultSchemes(void) {
    return @[ @"pikpak" ];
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
                   @"Schemes": SCDefaultSchemes() };
        }
        config = d;
    });
    return config;
}

static NSString *SCShortcutName(void) {
    NSString *n = SCConfig()[@"ShortcutName"];
    return [n length] ? n : SCDefaultShortcutName();
}

static NSSet<NSString *> *SCSchemes(void) {
    NSArray *arr = SCConfig()[@"Schemes"];
    if (![arr isKindOfClass:[NSArray class]] || ![arr count]) {
        arr = SCDefaultSchemes();
    }
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *s in arr) {
        if ([s isKindOfClass:[NSString class]] && [s length]) {
            [set addObject:s.lowercaseString];
        }
    }
    return set;
}

static BOOL SCMatches(NSString *scheme) {
    return scheme && [SCSchemes() containsObject:scheme.lowercaseString];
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
    if (url && SCMatches(url.scheme)) {
        NSLog(@"[PakToShortcuts] 拦截 %@ → 转发捷径「%@」", url, SCShortcutName());
        url = SCShortcutURLFor(url);
    }
    orig_openURL_options_completion(self, _cmd, url, options, completion);
}

static BOOL (*orig_openURL_legacy)(id, SEL, NSURL *);

static BOOL hook_openURL_legacy(id self, SEL _cmd, NSURL *url) {
    if (url && SCMatches(url.scheme)) {
        NSLog(@"[PakToShortcuts] 拦截(旧接口) %@ → 转发捷径「%@」", url, SCShortcutName());
        url = SCShortcutURLFor(url);
    }
    return orig_openURL_legacy(self, _cmd, url);
}

static BOOL (*orig_canOpenURL)(id, SEL, NSURL *);

static BOOL hook_canOpenURL(id self, SEL _cmd, NSURL *url) {
    // guest 没法声明 LSApplicationQueriesSchemes，应用若先探测 canOpenURL
    // 会拿到 NO 而不发起跳转；这里对目标 scheme 恒返回 YES。
    if (url && SCMatches(url.scheme)) {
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
        NSLog(@"[PakToShortcuts] 已挂载：schemes=%@ 捷径=「%@」",
              [SCSchemes() allObjects], SCShortcutName());
    });
}

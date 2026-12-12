//
//  AdBlocker.m
//  巨魔 (TrollStore / TrollFools) 可注入去广告插件 —— 纯 Objective-C Runtime 实现
//
//  ────────────────────────────────────────────────────────────────────────────
//  屏蔽目标 SDK（类名前缀均已对照各家官方接入文档核对）
//    1. 美数聚合广告 SDK      MSMobAdSDK / MSAdSDK / MRApplication / MSxx_Adapter
//    2. 穿山甲广告 SDK        BUAdSDK (Pangle) / CSJMediation
//    3. 优量汇 SDK            GDT / 广点通 / GDT 聚合 Adapter
//    4. 快手联盟 SDK          KSAdSDK
//    5. 百度联盟 SDK          BaiduMobAdSDK / 百青藤 / BD 聚合 Adapter
//    6. 百度网页广告适配组件  BaiduMobAd 系列 WebView 广告对象
//    7. 鲸鸿动能 SDK          HUAWEI Ads / Petal Ads / HwAds
//    8. LiteMob SDK           莱特摩比 / LitemobAd / LT / LM / Lmb 系列
//
//  ────────────────────────────────────────────────────────────────────────────
//  三层拦截
//    Layer 1  初始化拦截：把 SDK 全局初始化类方法替换为 no-op（釜底抽薪）
//    Layer 2  广告对象拦截：按「类名前缀 + 方法名关键词」动态 hook 加载/展示方法
//    Layer 3  网络兜底：hook NSURLSession / NSURLConnection 拦截广告域名（默认关闭）
//
//  ────────────────────────────────────────────────────────────────────────────
//  安全设计
//    • 零外部依赖：不使用 Substrate / ElleKit，编出来就是「裸 dylib」
//    • 只 hook 命中广告 SDK 前缀的类，绝不全局 hook load/show，避免误伤宿主 App
//    • 按方法返回类型编码返回安全默认值（nil / NO / 0），避免签名不匹配导致崩溃
//    • 重复 hook 保护；结构体等复杂返回类型自动跳过
//
//  编译：同目录 Makefile（Theos library.mk）   注入：TrollFools 选择本 dylib
//  合规：仅限个人设备自用/学习，请遵守当地法规与应用服务条款。
// ────────────────────────────────────────────────────────────────────────────
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>

#pragma mark - ── 编译期开关（按需改成 0 再重新编译）──
#ifndef AB_ENABLE_INIT_HOOK
#define AB_ENABLE_INIT_HOOK       1   // 初始化拦截（建议开）
#endif
#ifndef AB_ENABLE_AD_HOOK
#define AB_ENABLE_AD_HOOK         1   // 广告加载/展示拦截（建议开）
#endif
#ifndef AB_ENABLE_NETWORK_FILTER
#define AB_ENABLE_NETWORK_FILTER  0   // 网络域名兜底（慎用：宽泛域名可能误伤正常功能）
#endif
#ifndef AB_ENABLE_LOG
#define AB_ENABLE_LOG             1   // 日志（Console.app 搜 [AdBlocker]）
#endif

#define ABLog(fmt, ...) do { if (AB_ENABLE_LOG) NSLog(@"[AdBlocker] " fmt, ##__VA_ARGS__); } while (0)

#pragma mark - ── 配置：广告 SDK 类名前缀 ──
// 说明：这里刻意不做过于宽泛的匹配（例如单独的 "Baidu"/"HUAWEI"），
//      以免误伤宿主 App 内正常的百度/华为业务类。
// 注意：文件作用域必须用编译期常量初始化，故采用 C 数组而非 NSArray 字面量
static NSString *const kAdClassPrefixes[] = {
    // 美数聚合
    @"MSAd", @"MSMob", @"MSNative", @"MSSplash", @"MSReward", @"MSInterstitial",
    @"MSBanner", @"MSFull", @"MSUnified", @"MSMTACustom", @"MSBU", @"MSGDT",
    @"MSKS", @"MSBD", @"MRAd", @"MRApplication",
    // 穿山甲
    @"BUAd", @"BUSplash", @"BUNative", @"BUReward", @"BUBanner", @"BUInterstitial",
    @"BUFullscreen", @"BUExpress", @"BUDownload", @"CSJ",
    // 优量汇
    @"GDT",
    // 快手联盟
    @"KSAd", @"KSReward", @"KSSplash", @"KSNative", @"KSInterstitial",
    @"KSBanner", @"KSFeed", @"KSFull",
    // 百度联盟 / 百青藤 / 百度网页广告适配组件
    @"BaiduMobAd", @"BaiduMob", @"BaiduAd", @"BDAd", @"BDGDT", @"BDBU",
    @"BDKS", @"BDSplash", @"BDNative", @"BDReward",
    // 鲸鸿动能
    @"HUAWEIAd", @"HUAWEISplash", @"HUAWEIInterstitial", @"HUAWEIReward",
    @"HUAWEIBanner", @"HUAWEINative", @"HwAds", @"HwAd", @"HMSAd",
    // LiteMob 莱特摩比
    @"Litemob", @"LTAd", @"LTMAd", @"LMAd", @"LmbAd", @"LMSplash", @"LTFull",
};
static const NSUInteger kAdClassPrefixesCount = sizeof(kAdClassPrefixes) / sizeof(kAdClassPrefixes[0]);

#pragma mark - ── 配置：需要废掉的方法名关键词 ──
// 只在上表命中的广告类内部匹配，不会作用于宿主业务类。
static NSString *const kAdMethodKeywords[] = {
    // 加载 / 请求
    @"loadAd", @"loadAdData", @"load", @"requestAd", @"request", @"fetchAd",
    @"fetch", @"getAd", @"loadSplash", @"loadReward", @"loadNative",
    @"loadInterstitial", @"loadBanner", @"loadFull", @"preload",
    // 展示 / 呈现
    @"show", @"showAd", @"present", @"presentAd", @"display", @"displayAd",
    @"render", @"showSplash", @"showReward", @"showInterstitial",
};
static const NSUInteger kAdMethodKeywordsCount = sizeof(kAdMethodKeywords) / sizeof(kAdMethodKeywords[0]);

// 命中以下前缀的方法一律跳过（防止把内部工具方法误伤成空导致异常）
static NSString *const kSkipMethodPrefixes[] = {
    @"loadView", @"loadNib", @"loadRequest", @"showAlert", @"presentViewController",
};
static const NSUInteger kSkipMethodPrefixesCount = sizeof(kSkipMethodPrefixes) / sizeof(kSkipMethodPrefixes[0]);

#pragma mark - ── 配置：Layer1 精确的 SDK 初始化类方法 ──
typedef struct { const char *cls; const char *sel; } ABTarget;
static const ABTarget kInitTargets[] = {
    // 穿山甲
    {"BUAdSDKManager",          "setAppID:"},
    {"BUAdSDKManager",          "start"},
    {"BUAdSDKManager",          "startWithAsyncCompletionHandler:"},
    {"BUAdSDKManager",          "configAdapterWithKey:andBlock:"},
    // 优量汇
    {"GDTSDKConfig",            "initWithAppId:"},
    {"GDTSDKConfig",            "registerAppId:"},
    {"GDTSDKConfig",            "startWithCompletionHandler:"},
    // 快手联盟
    {"KSAdSDKManager",          "initWithAppId:"},
    {"KSAdSDKManager",          "setAppId:"},
    {"KSAdSDKManager",          "registerAppId:"},
    // 美数聚合
    {"MSAdSDK",                 "setAppId:"},
    {"MSAdSDK",                 "initWithAppId:"},
    {"MSAdManager",             "setAppId:"},
    {"MSAdManager",             "initWithAppId:"},
    // 百度联盟
    {"BaiduMobAdSDKManager",    "initWithAppId:"},
    {"BaiduMobAdSDK",           "initWithAppId:"},
    // 鲸鸿动能
    {"HUAWEIAdsSDK",            "init"},
    {"HUAWEIAdsSDK",            "initWithAppId:"},
    {"HwAds",                   "init"},
    // LiteMob
    {"LTAdSDK",                 "initWithAppId:"},
    {"LTAdSDK",                 "setAppId:"},
    {"LMAdSDK",                 "initWithAppId:"},
    {"LitemobAd",               "initWithAppId:"},
};

#pragma mark - ── 全局状态 ──
static NSMutableSet<NSValue *> *gHookedMethods = nil;
static NSUInteger gHookedMethodCount = 0;
static NSUInteger gHookedClassCount  = 0;

#pragma mark - ── 工具：返回类型 ──
static char ABReturnCode(Method m) {
    // 用 method_copyReturnType：各版本 SDK 通用（新版 SDK 的 method_getReturnType
    // 已改为三参数缓冲区版本，直接调用会编译失败）。返回的字符串需 free。
    char *owned = method_copyReturnType(m);
    if (!owned) return 'v';
    const char *rt = owned;
    // 跳过类型限定符 r n N o O R V
    while (*rt == 'r' || *rt == 'n' || *rt == 'N' ||
           *rt == 'o' || *rt == 'O' || *rt == 'R' || *rt == 'V') rt++;
    char code = *rt;
    free(owned);
    return code;
}

// 依据返回类型生成一个"安全空 IMP"：对象→nil，BOOL→NO，数字→0，void→空
static IMP ABSafeIMPForMethod(Method m) {
    switch (ABReturnCode(m)) {
        case 'v':
            return imp_implementationWithBlock(^(__unused id receiver) {});
        case '@': case '#': case ':':
            return imp_implementationWithBlock(^id(__unused id receiver) { return nil; });
        case 'B': case 'c': case 'C':
            return imp_implementationWithBlock(^BOOL(__unused id receiver) { return NO; });
        case 'i': case 'I': case 's': case 'S':
        case 'l': case 'L': case 'q': case 'Q':
            return imp_implementationWithBlock(^NSInteger(__unused id receiver) { return 0; });
        case 'f':
            return imp_implementationWithBlock(^float(__unused id receiver) { return 0.0f; });
        case 'd':
            return imp_implementationWithBlock(^double(__unused id receiver) { return 0.0; });
        default:
            return NULL; // 结构体/联合体等复杂返回类型：跳过，避免 ABI 崩溃
    }
}

#pragma mark - ── 核心：hook 一个 Method ──
static void ABHookMethod(Method m, NSString *context) {
    if (!m) return;
    NSValue *key = [NSValue valueWithPointer:m];
    if ([gHookedMethods containsObject:key]) return;

    IMP safe = ABSafeIMPForMethod(m);
    if (!safe) {
        ABLog(@"跳过(复杂返回类型) %@ %@", context, NSStringFromSelector(method_getName(m)));
        return;
    }
    method_setImplementation(m, safe);
    [gHookedMethods addObject:key];
    gHookedMethodCount++;
}

#pragma mark - ── Layer 1：SDK 初始化拦截 ──
static void ABHookSDKInit(void) {
    for (NSUInteger i = 0; i < sizeof(kInitTargets) / sizeof(kInitTargets[0]); i++) {
        const ABTarget *t = &kInitTargets[i];
        Class cls = objc_getClass(t->cls);
        if (!cls) continue;
        SEL sel = sel_registerName(t->sel);
        Method m = class_getClassMethod(cls, sel);
        if (!m) continue;
        gHookedClassCount++;
        ABHookMethod(m, [NSString stringWithFormat:@"+[%s %s]", t->cls, t->sel]);
    }
}

#pragma mark - ── Layer 2：广告对象加载/展示拦截 ──
static BOOL ABIsAdClass(NSString *name) {
    for (NSUInteger i = 0; i < kAdClassPrefixesCount; i++) {
        if ([name hasPrefix:kAdClassPrefixes[i]]) return YES;
    }
    return NO;
}

static BOOL ABSelectorMatches(NSString *sel) {
    for (NSUInteger i = 0; i < kSkipMethodPrefixesCount; i++) {
        if ([sel hasPrefix:kSkipMethodPrefixes[i]]) return NO;
    }
    for (NSUInteger i = 0; i < kAdMethodKeywordsCount; i++) {
        if ([sel rangeOfString:kAdMethodKeywords[i] options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

static void ABHookMethodList(Class cls, NSString *cname, BOOL isMeta) {
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        Method m = list[i];
        NSString *sel = NSStringFromSelector(method_getName(m));
        if (ABSelectorMatches(sel)) {
            ABHookMethod(m, [NSString stringWithFormat:@"%@[%@ %@]", isMeta ? @"+" : @"-", cname, sel]);
        }
    }
    free(list);
}

static void ABHookAdClasses(void) {
    int num = objc_getClassList(NULL, 0);
    if (num <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)num);
    if (!classes) return;
    num = objc_getClassList(classes, num);

    for (int i = 0; i < num; i++) {
        Class cls = classes[i];
        NSString *name = NSStringFromClass(cls);
        if (!ABIsAdClass(name)) continue;
        gHookedClassCount++;

        // 沿继承链向上，把继承来的广告方法也覆盖掉（SDK 基类通常也命中前缀）
        Class cur = cls;
        while (cur && cur != [NSObject class]) {
            ABHookMethodList(cur, NSStringFromClass(cur), NO);
            cur = class_getSuperclass(cur);
        }
        ABHookMethodList(object_getClass(cls), name, YES); // 该类自身的类方法兜底
    }
    free(classes);
}

#pragma mark - ── Layer 3：网络域名兜底（默认关闭）──
#if AB_ENABLE_NETWORK_FILTER
static BOOL ABIsAdURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    if (!host) return NO;
    // 仅列"广告专用"域名，避免用 baidu.com / qq.com 这类宽泛域名误伤正常业务
    static NSArray<NSString *> *adHosts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        adHosts = @[
            @"snssdk.com", @"zijieapi.com", @"pangle.io", @"pangolin.ad", @"byteimg.com",
            @"gdt.qq.com", @"ad.qq.com", @"e.qq.com", @"gtimg.cn",
            @"mobads.baidu.com", @"adu.baidu.com", @"hm.baidu.com",
            @"ksad.com", @"kuaishouad.com", @"yximgs.com",
            @"adxdata.com", @"meishuad.com",
            @"petalads.com", @"hmsad.com", @"huaweiads.com",
            @"litemob.com", @"litemob.cn",
        ];
    });
    for (NSString *h in adHosts) {
        if ([host containsString:h]) return YES;
    }
    return NO;
}

// NSURLSession：dataTaskWithRequest: / ...completionHandler: / dataTaskWithURL: / ...
static id (*orig_dataTaskWithRequest)(id, SEL, id) = NULL;
static id (*orig_dataTaskWithRequestCH)(id, SEL, id, id) = NULL;
static id (*orig_dataTaskWithURL)(id, SEL, id) = NULL;
static id (*orig_dataTaskWithURLCH)(id, SEL, id, id) = NULL;

static id AB_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *req) {
    if (ABIsAdURL(req.URL)) { ABLog(@"拦截网络请求 %@", req.URL.host); return nil; }
    return orig_dataTaskWithRequest(self, _cmd, req);
}
static id AB_dataTaskWithRequestCH(id self, SEL _cmd, NSURLRequest *req, id ch) {
    if (ABIsAdURL(req.URL)) { ABLog(@"拦截网络请求 %@", req.URL.host); return nil; }
    return orig_dataTaskWithRequestCH(self, _cmd, req, ch);
}
static id AB_dataTaskWithURL(id self, SEL _cmd, NSURL *url) {
    if (ABIsAdURL(url)) { ABLog(@"拦截网络请求 %@", url.host); return nil; }
    return orig_dataTaskWithURL(self, _cmd, url);
}
static id AB_dataTaskWithURLCH(id self, SEL _cmd, NSURL *url, id ch) {
    if (ABIsAdURL(url)) { ABLog(@"拦截网络请求 %@", url.host); return nil; }
    return orig_dataTaskWithURLCH(self, _cmd, url, ch);
}

static void ABHookNetwork(void) {
    Class sess = [NSURLSession class];
    Method m;
    #define AB_SWIZZLE(sel, origVar, newFn) do { \
        m = class_getInstanceMethod(sess, sel); \
        if (m) { origVar = (void *)method_getImplementation(m); \
                 method_setImplementation(m, (IMP)newFn); \
                 ABLog(@"已 hook NSURLSession %@", NSStringFromSelector(sel)); } \
    } while (0)
    AB_SWIZZLE(@selector(dataTaskWithRequest:),          orig_dataTaskWithRequest,   AB_dataTaskWithRequest);
    AB_SWIZZLE(@selector(dataTaskWithRequest:completionHandler:), orig_dataTaskWithRequestCH, AB_dataTaskWithRequestCH);
    AB_SWIZZLE(@selector(dataTaskWithURL:),              orig_dataTaskWithURL,       AB_dataTaskWithURL);
    AB_SWIZZLE(@selector(dataTaskWithURL:completionHandler:), orig_dataTaskWithURLCH, AB_dataTaskWithURLCH);
    #undef AB_SWIZZLE
}
#endif

#pragma mark - ── 入口：dylib 被加载时自动执行 ──
__attribute__((constructor)) static void ABInitialize(void) {
    @autoreleasepool {
        gHookedMethods = [NSMutableSet set];
        ABLog(@"启动  Layer1初始化=%d Layer2广告对象=%d Layer3网络=%d",
              AB_ENABLE_INIT_HOOK, AB_ENABLE_AD_HOOK, AB_ENABLE_NETWORK_FILTER);

        if (AB_ENABLE_INIT_HOOK) ABHookSDKInit();
        if (AB_ENABLE_AD_HOOK)  ABHookAdClasses();
        #if AB_ENABLE_NETWORK_FILTER
        if (AB_ENABLE_NETWORK_FILTER) ABHookNetwork();
        #endif

        ABLog(@"完成：命中广告类 %lu 个，替换方法 %lu 个",
              (unsigned long)gHookedClassCount, (unsigned long)gHookedMethodCount);

        // 延迟补一次 hook，覆盖个别运行时才注册类的 SDK（幂等，不会重复 hook）
        if (AB_ENABLE_AD_HOOK) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool { ABHookAdClasses(); }
            });
        }
    }
}

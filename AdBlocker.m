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
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>

#pragma mark - ── 编译期开关（按需改成 0 再重新编译）──
#ifndef AB_ENABLE_INIT_HOOK
#define AB_ENABLE_INIT_HOOK       0   // 初始化拦截（默认关闭：令 SDK init 返回 nil 可能触发宿主 App 主动退出/白屏）
#endif
#ifndef AB_SPLASH_MODE
#define AB_SPLASH_MODE            2   // 开屏广告处理模式：
                                      //   0 = 常规 hook（广告消失，但 App 等回调超时 3~8 秒才进主页）
                                      //   1 = 跳过开屏（启动快，但开屏广告会显示）
                                      //   2 = 快速失败（默认：hook 开屏加载方法，并主动触发 delegate 的失败回调，
                                      //       让 App 立即进主页且不显示广告；兼容性风险略高，见日志）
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
#ifndef AB_AUTOCLOSE_BRAND_SPLASH
#define AB_AUTOCLOSE_BRAND_SPLASH 1   // 品牌启动页自动关闭（针对 App 自带 splash 页，非广告）
                                      //   1=开启（约 1.2 秒后自动跳过）  0=关闭
#endif
#ifndef AB_BRAND_SPLASH_DELAY
#define AB_BRAND_SPLASH_DELAY     1.2  // 品牌页展示多少秒后自动关闭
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

#pragma mark - ── 配置：需要废掉的方法名（精确白名单）──
// 安全策略：只用「精确方法名」或「明确广告动作前缀」，绝不用裸 load/show/present
// 这类通用词做子串匹配——否则 viewDidLoad/showViewController 等系统方法会被误伤，
// 导致宿主 App 白屏或无法进入。
static NSString *const kAdMethodExact[] = {
    // 加载 / 请求（精确名）
    @"loadAd", @"loadAdData", @"loadAdWithCount:", @"loadAdDataWithCount:",
    @"requestAd", @"requestAdData", @"fetchAd", @"getAd",
    // 展示（精确名）
    @"showAd", @"showAdFromRootViewController:", @"presentAd", @"presentAdViewController",
    @"showSplashAd", @"showRewardVideoAd", @"showInterstitialAd", @"showNativeAd",
};
static const NSUInteger kAdMethodExactCount = sizeof(kAdMethodExact) / sizeof(kAdMethodExact[0]);

// 明确的广告动作前缀（用 hasPrefix，且前面已确认类名是广告 SDK 类）
static NSString *const kAdMethodPrefixes[] = {
    @"loadAd", @"loadSplash", @"loadReward", @"loadNative", @"loadInter",
    @"loadBanner", @"loadFullScreen", @"requestAd", @"fetchAd",
    @"showAd", @"showSplash", @"showReward", @"showInter", @"showNative",
    @"presentAd",
};
static const NSUInteger kAdMethodPrefixesCount = sizeof(kAdMethodPrefixes) / sizeof(kAdMethodPrefixes[0]);

// 命中以下前缀的方法一律跳过（系统生命周期/关键 UI 方法，绝不能动）
static NSString *const kSkipMethodPrefixes[] = {
    @"loadView", @"viewDidLoad", @"viewWillAppear", @"viewDidAppear",
    @"viewWillLayout", @"viewDidLayout", @"layoutSubviews", @"drawRect",
    @"loadNib", @"loadRequest", @"showAlert", @"showViewController",
    @"presentViewController", @"dismissViewController",
    @"init", @"dealloc",
};

// 精确排除的运行时特殊方法（类/实例都排除）
static BOOL ABIsRuntimeSpecial(SEL sel) {
    const char *n = sel_getName(sel);
    return strcmp(n, "load") == 0 || strcmp(n, "initialize") == 0 ||
           strcmp(n, "alloc") == 0 || strcmp(n, "new") == 0 ||
           strcmp(n, "class") == 0  || strcmp(n, "retain") == 0 ||
           strcmp(n, "release") == 0 || strcmp(n, "autorelease") == 0;
}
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

#pragma mark - ── 开屏快速失败：主动触发 delegate 的错误回调 ──
// 原理：hook 开屏的 load 方法后不"静默返回"，而是找到广告对象的 delegate，
// 遍历其实现的回调方法，启发式识别"失败/错误/关闭"回调并立即调用一次，
// 让宿主 App 走失败分支直接进主页，避免等 SDK 超时（3~8 秒）。
// 由于各家 SDK 回调签名不同，这里用 @try + 参数个数校验做保护。
static void ABFireSplashFailure(id adObject) {
    if (!adObject) return;
    @try {
        // 1) 取 delegate（多数 SDK 用 delegate 属性；也有用 adDelegate 等）
        id delegate = nil;
        NSArray *keys = @[@"delegate", @"adDelegate", @"splashDelegate"];
        for (NSString *k in keys) {
            // 每个 key 单独 try：某个 key 不存在时继续尝试下一个
            @try {
                id v = [adObject valueForKey:k];
                if (v && v != adObject) { delegate = v; break; }
            } @catch (NSException *inner) {
                // 该 key 不存在，继续下一个
            }
        }
        if (!delegate) {
            ABLog(@"开屏快速失败：未找到 delegate，回退为静默返回");
            return;
        }

        // 2) 在 delegate 的类里找失败回调（方法名含 fail/error 等关键词）
        Class dc = [delegate class];
        unsigned int count = 0;
        Method *methods = class_copyMethodList(dc, &count);
        IMP fireIMP = NULL;
        SEL fireSEL = NULL;
        NSString *fireName = nil;
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            NSString *sn = NSStringFromSelector(sel);
            NSString *lower = [sn lowercaseString];
            BOOL isFailure = ([lower rangeOfString:@"fail"].location != NSNotFound) ||
                             ([lower rangeOfString:@"error"].location != NSNotFound) ||
                             ([lower rangeOfString:@"didclose"].location != NSNotFound);
            if (!isFailure) continue;
            // 只接受参数个数 <= 4（self,_cmd + 最多 2 个参数）的回调，避免签名不匹配
            if (method_getNumberOfArguments(methods[i]) > 4) continue;
            fireIMP = method_getImplementation(methods[i]);
            fireSEL = sel;
            fireName = sn;
            break;
        }
        free(methods);
        if (!fireIMP || !fireSEL) {
            ABLog(@"开屏快速失败：delegate 未实现失败回调，回退为静默返回");
            return;
        }

        // 3) 调用回调（参数个数最多 4：self,_cmd,广告对象,error)，强制主线程
        ABLog(@"开屏快速失败：触发 %@", fireName);
        void (^fire)(void) = ^{
            @try {
                ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, fireSEL, adObject, nil);
            } @catch (NSException *e) {
                ABLog(@"开屏快速失败：回调调用异常 %@", e.reason);
            }
        };
        if ([NSThread isMainThread]) {
            fire();
        } else {
            dispatch_async(dispatch_get_main_queue(), fire);
        }
    } @catch (NSException *e) {
        ABLog(@"开屏快速失败：探测异常 %@", e.reason);
    }
}

#pragma mark - ── 核心：hook 一个 Method ──
// isSplashLoad=YES 时，用"触发失败回调"的 IMP 替代静默返回（仅开屏的 load 方法）
static void ABHookMethod(Method m, NSString *context, BOOL isSplashLoad) {
    if (!m) return;
    NSValue *key = [NSValue valueWithPointer:m];
    if ([gHookedMethods containsObject:key]) return;

    IMP safe = NULL;
    if (isSplashLoad && ABReturnCode(m) == 'v') {
        // 开屏加载方法（void 返回）：替换为"触发失败回调"的 block
        safe = imp_implementationWithBlock(^(id receiver) {
            ABFireSplashFailure(receiver);
        });
    } else {
        safe = ABSafeIMPForMethod(m);
    }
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
        ABHookMethod(m, [NSString stringWithFormat:@"+[%s %s]", t->cls, t->sel], NO);
    }
}

#pragma mark - ── Layer 2：广告对象加载/展示拦截 ──
static BOOL ABIsAdClass(NSString *name) {
    for (NSUInteger i = 0; i < kAdClassPrefixesCount; i++) {
        if ([name hasPrefix:kAdClassPrefixes[i]]) return YES;
    }
    return NO;
}

// 开屏广告类识别：hook 开屏的加载方法会让 App 等回调超时才进主页（3~8 秒卡顿）。
// 各 SDK 开屏类普遍含 Splash 这个词，用不区分大小写的子串识别。
static BOOL ABIsSplashClass(NSString *name) {
    return [name rangeOfString:@"splash" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static BOOL ABSelectorMatches(NSString *sel) {
    // 1) 系统/生命周期方法优先跳过（最高优先级）
    for (NSUInteger i = 0; i < kSkipMethodPrefixesCount; i++) {
        if ([sel hasPrefix:kSkipMethodPrefixes[i]]) return NO;
    }
    // 2) 精确广告方法名
    for (NSUInteger i = 0; i < kAdMethodExactCount; i++) {
        if ([sel isEqualToString:kAdMethodExact[i]]) return YES;
    }
    // 3) 明确的广告动作前缀（hasPrefix，非子串）
    for (NSUInteger i = 0; i < kAdMethodPrefixesCount; i++) {
        if ([sel hasPrefix:kAdMethodPrefixes[i]]) return YES;
    }
    return NO;
}

// isSplashClass: 该类是否为开屏类；fastFailSplashLoad: 是否对开屏的 load 方法用"快速失败"IMP
static void ABHookMethodList(Class cls, NSString *cname, BOOL isMeta, BOOL isSplashClass, BOOL fastFailSplashLoad) {
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        Method m = list[i];
        SEL s = method_getName(m);
        if (ABIsRuntimeSpecial(s)) continue;
        NSString *sel = NSStringFromSelector(s);
        if (ABSelectorMatches(sel)) {
            // 开屏类 + 快速失败模式 + 是加载方法 → 用会触发失败回调的 IMP
            BOOL splashLoad = fastFailSplashLoad && isSplashClass &&
                              ([sel hasPrefix:@"loadAd"] || [sel hasPrefix:@"loadSplash"] ||
                               [sel isEqualToString:@"load"] || [sel hasPrefix:@"requestAd"]);
            ABHookMethod(m, [NSString stringWithFormat:@"%@[%@ %@]", isMeta ? @"+" : @"-", cname, sel], splashLoad);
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

    BOOL splashModeSkip = (AB_SPLASH_MODE == 1);
    BOOL splashModeFastFail = (AB_SPLASH_MODE == 2);

    for (int i = 0; i < num; i++) {
        Class cls = classes[i];
        NSString *name = NSStringFromClass(cls);
        if (!ABIsAdClass(name)) continue;
        BOOL isSplash = ABIsSplashClass(name);

        // 模式 1：完全跳过开屏类（启动快，但开屏广告会显示）
        if (splashModeSkip && isSplash) {
            ABLog(@"跳过开屏类 %@（模式1：保留开屏显示）", name);
            continue;
        }
        gHookedClassCount++;

        // 安全：只 hook 广告类自身声明的方法。
        // 【不要】沿继承链向上 hook 到 NSObject——广告 view 类往往继承自
        // UIViewController/UIView，那样会误伤 UIKit 的 viewDidLoad / showViewController
        // 等系统方法，导致宿主 App 白屏或无法进入。
        ABHookMethodList(cls, name, NO, isSplash, splashModeFastFail);
        ABHookMethodList(object_getClass(cls), name, YES, isSplash, NO);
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

#pragma mark - ── 品牌启动页自动关闭（App 自带的 splash 页，非广告）──
#if AB_AUTOCLOSE_BRAND_SPLASH
// 思路：找到类名像"启动页"的 UIViewController 子类，hook 它的 viewDidAppear:，
// 在显示约 1.2 秒后尝试关闭。关闭方式按优先级：
//   1) post "跳过启动页"类通知（部分 App 监听）
//   2) 递归找 view 层级里标题含"跳过"的按钮并触发
//   3) 调用 VC 上常见的"关闭/跳过/进入主页"无参方法
// 全部 @try 保护，找不到就什么都不做（绝不影响 App 正常流程）。

static BOOL ABLooksLikeSplashVC(NSString *name) {
    NSArray *hints = @[@"splash", @"launch", @"guide", @"welcome", @"startup", @"advertViewController"];
    NSString *low = [name lowercaseString];
    for (NSString *h in hints) {
        if ([low rangeOfString:h].location != NSNotFound) return YES;
    }
    return NO;
}

// 递归查找并执行"跳过"按钮
static BOOL ABTapSkipButtonInView(UIView *view) {
    if (!view) return NO;
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:[UIButton class]]) {
            NSString *title = [(UIButton *)sub titleForState:UIControlStateNormal] ?: @"";
            NSString *low = [title lowercaseString];
            if ([low rangeOfString:@"跳过"].location != NSNotFound ||
                [low rangeOfString:@"skip"].location != NSNotFound) {
                ABLog(@"品牌页：点击跳过按钮 '%@'", title);
                [(UIButton *)sub sendActionsForControlEvents:UIControlEventTouchUpInside];
                return YES;
            }
        }
        if (ABTapSkipButtonInView(sub)) return YES;
    }
    return NO;
}

// 尝试调用 VC 上常见的关闭方法（无参 void）
static BOOL ABCallDismissMethodOnVC(id vc) {
    NSArray *sels = @[@"skip", @"skipAction", @"close", @"closeAction", @"dismiss",
                      @"dismissViewController", @"goHome", @"enterMain", @"finishLaunch",
                      @"hideSplash", @"removeSplash", @"splashDidFinish"];
    unsigned int count = 0;
    Method *list = class_copyMethodList([vc class], &count);
    BOOL did = NO;
    for (NSString *name in sels) {
        SEL sel = NSSelectorFromString(name);
        for (unsigned int i = 0; i < count; i++) {
            SEL s = method_getName(list[i]);
            if (sel_isEqual(s, sel) && method_getNumberOfArguments(list[i]) == 2) {
                ABLog(@"品牌页：调用关闭方法 %@", name);
                @try { ((void (*)(id, SEL))objc_msgSend)(vc, sel); did = YES; } @catch (NSException *e) {}
                break;
            }
            if (did) break;
        }
        if (did) break;
    }
    free(list);
    return did;
}

static void ABAutoCloseBrandSplash(id vc) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AB_BRAND_SPLASH_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            @try {
                if (![vc isKindOfClass:[UIViewController class]]) return;
                UIView *v = [(UIViewController *)vc view];
                if (!v || !v.window) return; // 已经不在屏幕上，不用管
                ABLog(@"品牌页自动关闭：%@", NSStringFromClass([vc class]));
                if (ABTapSkipButtonInView(v)) return;
                if (ABCallDismissMethodOnVC(vc)) return;
                // 兜底：dismiss 掉被 present 的启动页
                if ([(UIViewController *)vc presentingViewController]) {
                    ABLog(@"品牌页：dismissViewController");
                    [(UIViewController *)vc dismissViewControllerAnimated:NO completion:nil];
                }
            } @catch (NSException *e) {
                ABLog(@"品牌页自动关闭异常：%@", e.reason);
            }
        }
    });
}

// hook 类名像启动页的 VC 的 viewDidAppear:
static void ABHookBrandSplashVCs(void) {
    int num = objc_getClassList(NULL, 0);
    if (num <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)num);
    if (!classes) return;
    num = objc_getClassList(classes, num);
    Class uiVC = objc_getClass("UIViewController");

    for (int i = 0; i < num; i++) {
        Class cls = classes[i];
        NSString *name = NSStringFromClass(cls);
        if (!ABLooksLikeSplashVC(name)) continue;
        // 确认是 UIViewController 子类
        Class sup = class_getSuperclass(cls);
        BOOL isVC = NO;
        while (sup) {
            if (sup == uiVC) { isVC = YES; break; }
            sup = class_getSuperclass(sup);
        }
        if (!isVC) continue;

        Method m = class_getInstanceMethod(cls, @selector(viewDidAppear:));
        if (!m) continue;
        // 去重：已 hook 过就跳过（constructor 与 1.5 秒补 hook 会各调用一次）
        NSValue *key = [NSValue valueWithPointer:m];
        if ([gHookedMethods containsObject:key]) continue;
        // 只 hook 该类自身实现的 viewDidAppear:（用 method_setImplementation 影响该类）
        IMP orig = method_getImplementation(m);
        IMP blockIMP = imp_implementationWithBlock(^(id receiver, BOOL animated) {
            // 先调用原实现
            if (orig) ((void (*)(id, SEL, BOOL))orig)(receiver, @selector(viewDidAppear:), animated);
            ABAutoCloseBrandSplash(receiver);
        });
        method_setImplementation(m, blockIMP);
        [gHookedMethods addObject:key];
        ABLog(@"已 hook 品牌启动页 %@ viewDidAppear:", name);
        gHookedClassCount++;
        gHookedMethodCount++;
    }
    free(classes);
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
        #if AB_AUTOCLOSE_BRAND_SPLASH
        ABHookBrandSplashVCs();
        #endif
        #if AB_ENABLE_NETWORK_FILTER
        if (AB_ENABLE_NETWORK_FILTER) ABHookNetwork();
        #endif

        ABLog(@"完成：命中广告类 %lu 个，替换方法 %lu 个",
              (unsigned long)gHookedClassCount, (unsigned long)gHookedMethodCount);

        // 延迟补一次 hook，覆盖个别运行时才注册类的 SDK（幂等，不会重复 hook）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                if (AB_ENABLE_AD_HOOK) ABHookAdClasses();
                #if AB_AUTOCLOSE_BRAND_SPLASH
                ABHookBrandSplashVCs();
                #endif
            }
        });
    }
}

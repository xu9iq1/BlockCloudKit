#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#if __IPHONE_OS_VERSION_MAX_ALLOWED < 180000
@interface UITab : NSObject
- (instancetype)initWithTitle:(NSString *)title
                        image:(UIImage *)image
                   identifier:(NSString *)identifier
       viewControllerProvider:(UIViewController * _Nullable (^)(void))viewControllerProvider;
@property (nonatomic, copy, readonly) NSString *identifier;
@end

@interface UISearchTab : UITab
- (instancetype)initWithViewControllerProvider:(UIViewController * _Nullable (^)(void))viewControllerProvider;
@end

@interface UITabBarController (BiliGlassTabCompatibility)
@property (nonatomic, copy) NSArray<UITab *> *tabs;
@end
#endif

static NSString * const kBiliMainTabBarClass = @"BBPhoneTabBarControllerV2";
static NSString * const kBiliNavControllerClass = @"BFCNavigationController";
static NSString * const kBiliRouterClass = @"BFCRouter";
static NSString * const kBiliSearchURL = @"bilibili://search";
static NSArray<NSString *> *kBiliMessageURLs;
static const BOOL kEnableClearGlassTabBar = YES;

static char kDelegateProxyKey;
static char kRebuildingKey;
static char kMessageControllerKey;
static char kMessageFallbackKey;
static char kIsInjectedMsgRootKey;
static char kGlassEffectUpdatedKey;

static void (*biliOriginalSetDelegate)(UITabBarController *, SEL, id);
static void (*biliOriginalSetViewControllers)(UITabBarController *, SEL, NSArray<UIViewController *> *, BOOL);
static void (*biliOriginalViewWillAppear)(UIViewController *, SEL, BOOL);
static void (*biliOriginalLayoutSubviews)(UITabBar *, SEL);

static BOOL biliOpenRouteURL(NSString *urlString);
static void triggerBiliSearch(UITabBarController *tabBarController);

@interface BiliTabDelegateProxy : NSObject <UITabBarControllerDelegate>
@property (nonatomic, weak) id<UITabBarControllerDelegate> originalDelegate;
- (instancetype)initWithDelegate:(id<UITabBarControllerDelegate>)delegate;
@end

@implementation BiliTabDelegateProxy

- (instancetype)initWithDelegate:(id<UITabBarControllerDelegate>)delegate {
    self = [super init];
    if (self) {
        _originalDelegate = delegate;
    }
    return self;
}

- (BOOL)tabBarController:(UITabBarController *)tabBarController shouldSelectTab:(id)tab {
    Class searchTabClass = NSClassFromString(@"UISearchTab");
    BOOL isSearchTab = searchTabClass && [tab isKindOfClass:searchTabClass];
    NSString *identifier = nil;
    SEL identifierSelector = NSSelectorFromString(@"identifier");
    if ([tab respondsToSelector:identifierSelector]) {
        identifier = ((id (*)(id, SEL))objc_msgSend)(tab, identifierSelector);
    }

    if (isSearchTab || [identifier isEqualToString:@"bili.glass.tab.search"]) {
        __weak UITabBarController *weakController = tabBarController;
        dispatch_async(dispatch_get_main_queue(), ^{
            UITabBarController *controller = weakController;
            if (controller) {
                triggerBiliSearch(controller);
            }
        });
        return NO;
    }

    if ([identifier isEqualToString:@"bili.glass.tab.message.fallback"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSString *url in kBiliMessageURLs) {
                if (biliOpenRouteURL(url)) {
                    break;
                }
            }
        });
        return NO;
    }

    id<UITabBarControllerDelegate> delegate = self.originalDelegate;
    SEL selector = @selector(tabBarController:shouldSelectTab:);
    if ([delegate respondsToSelector:selector]) {
        return ((BOOL (*)(id, SEL, UITabBarController *, id))objc_msgSend)(delegate, selector, tabBarController, tab);
    }
    return YES;
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.originalDelegate respondsToSelector:selector];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    NSMethodSignature *signature = [super methodSignatureForSelector:selector];
    if (signature) {
        return signature;
    }
    return [(id)self.originalDelegate methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    id<UITabBarControllerDelegate> delegate = self.originalDelegate;
    if ([delegate respondsToSelector:invocation.selector]) {
        [invocation invokeWithTarget:delegate];
    }
}

@end

static id biliSharedRouter(void) {
    Class routerClass = NSClassFromString(kBiliRouterClass);
    SEL sharedSelector = NSSelectorFromString(@"shared");
    if (!routerClass || ![routerClass respondsToSelector:sharedSelector]) {
        return nil;
    }
    @try {
        return ((id (*)(id, SEL))objc_msgSend)((id)routerClass, sharedSelector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL biliOpenRouteURL(NSString *urlString) {
    id router = biliSharedRouter();
    SEL processSelector = NSSelectorFromString(@"processUrl:animated:");
    if (!router || ![router respondsToSelector:processSelector]) {
        return NO;
    }

    NSURL *url = [NSURL URLWithString:urlString];
    if (url) {
        @try {
            BOOL opened = ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(router, processSelector, url, YES);
            if (opened) {
                return YES;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    @try {
        return ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(router, processSelector, urlString, YES);
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static UIViewController *biliMatchViewControllerForURLs(NSArray<NSString *> *urls) {
    id router = biliSharedRouter();
    if (!router) {
        return nil;
    }

    NSArray<NSString *> *selectors = @[@"matchNativeController:", @"pgc_matchNativeControllerWithUrl:"];
    for (NSString *urlString in urls) {
        NSURL *url = [NSURL URLWithString:urlString];
        NSArray *arguments = url ? @[url, urlString] : @[urlString];
        for (NSString *selectorName in selectors) {
            SEL selector = NSSelectorFromString(selectorName);
            if (![router respondsToSelector:selector]) {
                continue;
            }
            for (id argument in arguments) {
                @try {
                    id result = ((id (*)(id, SEL, id))objc_msgSend)(router, selector, argument);
                    if ([result isKindOfClass:[UIViewController class]]) {
                        return result;
                    }
                } @catch (__unused NSException *exception) {
                }
            }
        }
    }
    return nil;
}

static BOOL biliViewIsVisible(UIView *view) {
    return !view.hidden && view.alpha > 0.01 && CGRectIntersectsRect(view.bounds, view.superview.bounds);
}

static UIControl *biliFindSearchControlInView(UIView *view) {
    if (!view || view.hidden || view.alpha <= 0.01) {
        return nil;
    }

    NSString *className = NSStringFromClass(object_getClass(view));
    if ([view isKindOfClass:[UIControl class]] &&
        [className rangeOfString:@"Search" options:NSCaseInsensitiveSearch].location != NSNotFound &&
        (!view.superview || biliViewIsVisible(view))) {
        return (UIControl *)view;
    }

    for (UIView *subview in view.subviews) {
        UIControl *match = biliFindSearchControlInView(subview);
        if (match) {
            return match;
        }
    }
    return nil;
}

static void triggerBiliSearch(UITabBarController *tabBarController) {
    if (biliOpenRouteURL(kBiliSearchURL)) {
        return;
    }

    UIViewController *visibleController = tabBarController.selectedViewController;
    if ([visibleController isKindOfClass:[UINavigationController class]]) {
        visibleController = ((UINavigationController *)visibleController).visibleViewController;
    } else if (visibleController.navigationController) {
        visibleController = visibleController.navigationController.visibleViewController ?: visibleController;
    }

    UINavigationController *navigationController = visibleController.navigationController;
    UIControl *searchControl = navigationController
        ? biliFindSearchControlInView(navigationController.navigationBar)
        : nil;
    if (!searchControl) {
        searchControl = biliFindSearchControlInView(visibleController.view);
    }
    [searchControl sendActionsForControlEvents:UIControlEventTouchUpInside];
}

static BOOL biliContainsAny(NSString *text, NSArray<NSString *> *hints) {
    for (NSString *hint in hints) {
        if ([text rangeOfString:hint options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static void biliAppendControllerDetails(UIViewController *controller, NSMutableString *details, NSUInteger depth) {
    if (!controller || depth > 3) {
        return;
    }
    [details appendFormat:@" %@ %@ %@", controller.title ?: @"", controller.tabBarItem.title ?: @"",
     NSStringFromClass(object_getClass(controller)) ?: @""];
    if ([controller isKindOfClass:[UINavigationController class]]) {
        UINavigationController *navigationController = (UINavigationController *)controller;
        biliAppendControllerDetails(navigationController.visibleViewController, details, depth + 1);
        if (navigationController.viewControllers.count > 0) {
            biliAppendControllerDetails(navigationController.viewControllers.firstObject, details, depth + 1);
        }
    }
}

static NSInteger biliCategoryForController(UIViewController *controller) {
    NSMutableString *details = [NSMutableString string];
    biliAppendControllerDetails(controller, details, 0);
    if (biliContainsAny(details, @[@"首页", @"HomeViewController", @"Home", @"Pegasus"])) {
        return 0;
    }
    if (biliContainsAny(details, @[@"动态", @"Dynamic", @"Following"])) {
        return 1;
    }
    if (biliContainsAny(details, @[@"我的", @"Mine", @"Profile"])) {
        return 2;
    }
    return NSNotFound;
}

static id biliAllocate(Class cls) {
    if (!cls) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(alloc));
}

static UITab *biliCreateTab(Class tabClass, NSString *title, UIImage *image, NSString *identifier,
                            UIViewController *viewController) API_AVAILABLE(ios(18.0)) {
    SEL initializer = NSSelectorFromString(@"initWithTitle:image:identifier:viewControllerProvider:");
    if (!tabClass || ![tabClass instancesRespondToSelector:initializer]) {
        return nil;
    }
    UIViewController *(^provider)(void) = ^UIViewController *{
        return viewController;
    };
    id allocated = biliAllocate(tabClass);
    return ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(allocated, initializer, title, image, identifier, provider);
}

static UIImage *biliTabImage(UIViewController *controller, NSString *fallbackSymbol) {
    UIImage *image = controller.tabBarItem.image;
    return image ?: [UIImage systemImageNamed:fallbackSymbol];
}

static UINavigationController *biliWrapMessageController(UIViewController *messageController,
                                                          UIViewController *homeController) {
    Class navigationClass = NSClassFromString(kBiliNavControllerClass);
    UINavigationController *homeNavigationController = homeController.navigationController;
    if (!homeNavigationController && [homeController isKindOfClass:[UINavigationController class]]) {
        homeNavigationController = (UINavigationController *)homeController;
    }
    Class homeNavigationClass = homeNavigationController ? object_getClass(homeNavigationController) : Nil;

    NSMutableArray *candidates = [NSMutableArray array];
    if (navigationClass) {
        [candidates addObject:(id)navigationClass];
    }
    if (homeNavigationClass) {
        [candidates addObject:(id)homeNavigationClass];
    }
    [candidates addObject:[UINavigationController class]];
    for (id candidate in candidates) {
        Class cls = (Class)candidate;
        if (![cls isSubclassOfClass:[UINavigationController class]]) {
            continue;
        }
        SEL initializer = @selector(initWithRootViewController:);
        if (![cls instancesRespondToSelector:initializer]) {
            continue;
        }
        @try {
            id allocated = biliAllocate(cls);
            id result = ((id (*)(id, SEL, id))objc_msgSend)(allocated, initializer, messageController);
            if ([result isKindOfClass:[UINavigationController class]]) {
                return result;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return nil;
}

static UIViewController *biliMessageControllerForTabBar(UITabBarController *tabBarController,
                                                        UIViewController *homeController,
                                                        BOOL *isFallback) {
    UIViewController *cached = objc_getAssociatedObject(tabBarController, &kMessageControllerKey);
    if (cached) {
        *isFallback = [objc_getAssociatedObject(tabBarController, &kMessageFallbackKey) boolValue];
        return cached;
    }

    UIViewController *messageRoot = biliMatchViewControllerForURLs(kBiliMessageURLs);
    if (messageRoot) {
        messageRoot.title = @"消息";
        messageRoot.hidesBottomBarWhenPushed = NO;
        objc_setAssociatedObject(messageRoot, &kIsInjectedMsgRootKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SEL hideBackButtonSelector = @selector(setHidesBackButton:);
        if ([messageRoot.navigationItem respondsToSelector:hideBackButtonSelector]) {
            messageRoot.navigationItem.hidesBackButton = YES;
        }
        UINavigationController *wrapper = biliWrapMessageController(messageRoot, homeController);
        cached = wrapper ?: messageRoot;
        *isFallback = NO;
    } else {
        cached = [[UIViewController alloc] init];
        cached.title = @"消息";
        *isFallback = YES;
    }

    objc_setAssociatedObject(tabBarController, &kMessageControllerKey, cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tabBarController, &kMessageFallbackKey, @(*isFallback), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return cached;
}

static UISearchTab *biliCreateSearchTab(Class searchTabClass) API_AVAILABLE(ios(18.0)) {
    UIViewController *(^provider)(void) = ^UIViewController *{
        return [[UIViewController alloc] init];
    };

    SEL providerInitializer = NSSelectorFromString(@"initWithViewControllerProvider:");
    if ([searchTabClass instancesRespondToSelector:providerInitializer]) {
        @try {
            id allocated = biliAllocate(searchTabClass);
            id result = ((id (*)(id, SEL, id))objc_msgSend)(allocated, providerInitializer, provider);
            if ([result isKindOfClass:searchTabClass]) {
                return result;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    SEL tabInitializer = NSSelectorFromString(@"initWithTitle:image:identifier:viewControllerProvider:");
    if ([searchTabClass instancesRespondToSelector:tabInitializer]) {
        @try {
            id allocated = biliAllocate(searchTabClass);
            id result = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(
                allocated, tabInitializer, @"Search", [UIImage systemImageNamed:@"magnifyingglass"],
                @"bili.glass.tab.search", provider);
            if ([result isKindOfClass:searchTabClass]) {
                return result;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    SEL defaultInitializer = @selector(init);
    if ([searchTabClass instancesRespondToSelector:defaultInitializer]) {
        @try {
            id result = ((id (*)(id, SEL))objc_msgSend)(biliAllocate(searchTabClass), defaultInitializer);
            if ([result isKindOfClass:searchTabClass]) {
                return result;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return nil;
}

static void biliAttachDelegateProxy(UITabBarController *tabBarController) {
    id currentDelegate = tabBarController.delegate;
    BiliTabDelegateProxy *proxy = objc_getAssociatedObject(tabBarController, &kDelegateProxyKey);
    if (proxy && currentDelegate == proxy) {
        return;
    }
    if (!proxy) {
        proxy = [[BiliTabDelegateProxy alloc] initWithDelegate:currentDelegate];
        objc_setAssociatedObject(tabBarController, &kDelegateProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (currentDelegate != proxy) {
        proxy.originalDelegate = currentDelegate;
    }
    if (biliOriginalSetDelegate) {
        biliOriginalSetDelegate(tabBarController, @selector(setDelegate:), proxy);
    }
}

static void biliHookSetDelegate(UITabBarController *tabBarController, SEL selector, id delegate) {
    if (!delegate) {
        biliOriginalSetDelegate(tabBarController, selector, nil);
        objc_setAssociatedObject(tabBarController, &kDelegateProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    if ([delegate isKindOfClass:[BiliTabDelegateProxy class]]) {
        objc_setAssociatedObject(tabBarController, &kDelegateProxyKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        biliOriginalSetDelegate(tabBarController, selector, delegate);
        return;
    }

    BiliTabDelegateProxy *proxy = objc_getAssociatedObject(tabBarController, &kDelegateProxyKey);
    if (!proxy) {
        proxy = [[BiliTabDelegateProxy alloc] initWithDelegate:delegate];
        objc_setAssociatedObject(tabBarController, &kDelegateProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        proxy.originalDelegate = delegate;
    }
    biliOriginalSetDelegate(tabBarController, selector, proxy);
}

static void biliOriginalOrRebuildTabs(UITabBarController *tabBarController, SEL selector,
                                      NSArray<UIViewController *> *viewControllers, BOOL animated) {
    biliOriginalSetViewControllers(tabBarController, selector, viewControllers, animated);
}

static void biliHookSetViewControllers(UITabBarController *tabBarController, SEL selector,
                                       NSArray<UIViewController *> *viewControllers, BOOL animated) {
    if ([objc_getAssociatedObject(tabBarController, &kRebuildingKey) boolValue]) {
        biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
        return;
    }

    Class searchTabClass = NSClassFromString(@"UISearchTab");
    if (!searchTabClass) {
        biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
        return;
    }

    NSMutableArray<UIViewController *> *categories[3] = {
        [NSMutableArray array], [NSMutableArray array], [NSMutableArray array]
    };
    for (UIViewController *controller in viewControllers) {
        NSInteger category = biliCategoryForController(controller);
        if (category != NSNotFound && categories[category].count == 0) {
            [categories[category] addObject:controller];
        }
    }

    BOOL hasHomeAndMine = categories[0].count > 0 && categories[2].count > 0;
    Class mainTabBarClass = NSClassFromString(kBiliMainTabBarClass);
    BOOL isMainTabBar = (mainTabBarClass && [tabBarController isKindOfClass:mainTabBarClass]) || hasHomeAndMine;
    if (!isMainTabBar || !hasHomeAndMine) {
        biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
        return;
    }

    if (@available(iOS 18.0, *)) {
        SEL setTabsSelector = NSSelectorFromString(@"setTabs:");
        Class tabClass = NSClassFromString(@"UITab");
        if (!tabClass || ![tabBarController respondsToSelector:setTabsSelector]) {
            biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
            return;
        }

        UIViewController *homeController = categories[0].firstObject;
        UIViewController *dynamicController = categories[1].firstObject;
        UIViewController *mineController = categories[2].firstObject;
        BOOL messageFallback = NO;
        UIViewController *messageController = biliMessageControllerForTabBar(tabBarController, homeController, &messageFallback);

        NSMutableArray *tabs = [NSMutableArray array];
        UITab *homeTab = biliCreateTab(tabClass, @"首页", biliTabImage(homeController, @"house"),
                                      @"bili.glass.tab.home", homeController);
        if (homeTab) {
            [tabs addObject:homeTab];
        }
        UITab *dynamicTab = nil;
        if (dynamicController) {
            dynamicTab = biliCreateTab(tabClass, @"动态", biliTabImage(dynamicController, @"sparkles"),
                                       @"bili.glass.tab.dynamic", dynamicController);
            if (dynamicTab) {
                [tabs addObject:dynamicTab];
            }
        }

        UITab *messageTab = biliCreateTab(tabClass, @"消息", [UIImage systemImageNamed:@"envelope"],
                                         messageFallback ? @"bili.glass.tab.message.fallback" : @"bili.glass.tab.message",
                                         messageController);
        if (messageTab) {
            [tabs addObject:messageTab];
        }

        UITab *mineTab = biliCreateTab(tabClass, @"我的", biliTabImage(mineController, @"person"),
                                      @"bili.glass.tab.mine", mineController);
        if (mineTab) {
            [tabs addObject:mineTab];
        }
        UISearchTab *searchTab = biliCreateSearchTab(searchTabClass);
        if (searchTab) {
            [tabs addObject:searchTab];
        }
        if (!homeTab || !messageTab || !mineTab || !searchTab || (dynamicController && !dynamicTab)) {
            biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
            return;
        }

        biliAttachDelegateProxy(tabBarController);
        objc_setAssociatedObject(tabBarController, &kRebuildingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(tabBarController, setTabsSelector, tabs);
        } @finally {
            objc_setAssociatedObject(tabBarController, &kRebuildingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }

    biliOriginalOrRebuildTabs(tabBarController, selector, viewControllers, animated);
}

static void biliHookViewWillAppear(UIViewController *viewController, SEL selector, BOOL animated) {
    biliOriginalViewWillAppear(viewController, selector, animated);
    if ([objc_getAssociatedObject(viewController, &kIsInjectedMsgRootKey) boolValue]) {
        viewController.navigationItem.hidesBackButton = YES;
        viewController.navigationItem.leftBarButtonItem = nil;
        viewController.navigationItem.leftBarButtonItems = nil;
    }
}

static void biliUpdateGlassEffectsInView(UIView *view, Class glassEffectClass) {
    if ([view isKindOfClass:[UIVisualEffectView class]]) {
        UIVisualEffectView *effectView = (UIVisualEffectView *)view;
        if (!objc_getAssociatedObject(effectView, &kGlassEffectUpdatedKey) &&
            [effectView.effect isKindOfClass:glassEffectClass]) {
            SEL effectSelector = NSSelectorFromString(@"effectWithStyle:");
            if ([glassEffectClass respondsToSelector:effectSelector]) {
                @try {
                    id clearEffect = ((id (*)(id, SEL, NSInteger))objc_msgSend)((id)glassEffectClass, effectSelector, 1);
                    if (clearEffect) {
                        effectView.effect = clearEffect;
                        effectView.tintColor = nil;
                    }
                } @catch (__unused NSException *exception) {
                }
            }
            objc_setAssociatedObject(effectView, &kGlassEffectUpdatedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    for (UIView *subview in view.subviews) {
        biliUpdateGlassEffectsInView(subview, glassEffectClass);
    }
}

static void biliHookLayoutSubviews(UITabBar *tabBar, SEL selector) {
    biliOriginalLayoutSubviews(tabBar, selector);
    if (!kEnableClearGlassTabBar) {
        return;
    }
    tabBar.backgroundColor = [UIColor clearColor];
    Class glassEffectClass = NSClassFromString(@"UIGlassEffect");
    SEL effectSelector = NSSelectorFromString(@"effectWithStyle:");
    if (glassEffectClass && [glassEffectClass respondsToSelector:effectSelector]) {
        for (UIView *subview in tabBar.subviews) {
            biliUpdateGlassEffectsInView(subview, glassEffectClass);
        }
    }
}

static void biliSwizzleInstanceMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (method) {
        *original = method_setImplementation(method, replacement);
    }
}

__attribute__((constructor))
static void BiliGlassTabInit(void) {
    kBiliMessageURLs = @[
        @"bilibili://link/im_home",
        @"bilibili://im/home",
        @"bilibili://link/message",
        @"bilibili://message",
        @"bilibili://im"
    ];

    biliSwizzleInstanceMethod([UITabBarController class], @selector(setDelegate:),
                              (IMP)biliHookSetDelegate, (IMP *)&biliOriginalSetDelegate);
    biliSwizzleInstanceMethod([UITabBarController class], @selector(setViewControllers:animated:),
                              (IMP)biliHookSetViewControllers, (IMP *)&biliOriginalSetViewControllers);
    biliSwizzleInstanceMethod([UIViewController class], @selector(viewWillAppear:),
                              (IMP)biliHookViewWillAppear, (IMP *)&biliOriginalViewWillAppear);
    biliSwizzleInstanceMethod([UITabBar class], @selector(layoutSubviews),
                              (IMP)biliHookLayoutSubviews, (IMP *)&biliOriginalLayoutSubviews);
}

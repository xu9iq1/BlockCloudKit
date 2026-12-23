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
static char kMessageTabKey;
static char kMessageFallbackKey;
static char kInitialHomeSelectionVerificationScheduledKey;
static char kIsInjectedMsgRootKey;
static char kGlassEffectUpdatedKey;

static UIImage *gCapturedEnvelopeImage;
static UIImage *gMsgUnselectedLightIcon = nil;
static UIImage *gMsgUnselectedDarkIcon = nil;
static UIImage *gMsgSelectedIcon = nil;
static UITabBarController *gMainTabBarController;
static UIUserInterfaceStyle gLastAppliedStyle = UIUserInterfaceStyleUnspecified;

static void (*biliOriginalSetDelegate)(UITabBarController *, SEL, id);
static void (*biliOriginalSetViewControllers)(UITabBarController *, SEL, NSArray<UIViewController *> *, BOOL);
static void (*biliOriginalViewWillAppear)(UIViewController *, SEL, BOOL);
static void (*biliOriginalViewDidLayoutSubviews)(UIViewController *, SEL);
static void (*biliOriginalViewDidAppear)(UIViewController *, SEL, BOOL);
static void (*biliOriginalLayoutSubviews)(UITabBar *, SEL);

static BOOL biliOpenRouteURL(NSString *urlString);
static void triggerBiliSearch(UITabBarController *tabBarController);
static void biliUpdateMessageTabImage(UITabBarController *tabBarController, BOOL selected);
static void biliApplyMessageIconsToTabBarController(UITabBarController *tabBarController);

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

- (BOOL)tabBarController:(UITabBarController *)tabBarController shouldSelectTab:(UITab *)tab {
    BOOL isSearchTab = [tab isKindOfClass:NSClassFromString(@"UISearchTab")];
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

- (void)tabBarController:(UITabBarController *)tabBarController didSelectTab:(UITab *)tab {
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    BOOL isMessageTab = messageTab && tab == messageTab;
    biliUpdateMessageTabImage(tabBarController, isMessageTab);

    id<UITabBarControllerDelegate> delegate = self.originalDelegate;
    SEL selector = @selector(tabBarController:didSelectTab:);
    if ([delegate respondsToSelector:selector]) {
        ((void (*)(id, SEL, UITabBarController *, id))objc_msgSend)(delegate, selector, tabBarController, tab);
    }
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

static CGFloat biliDisplayScale(UITabBarController *tabBarController) {
    CGFloat scale = tabBarController.traitCollection.displayScale;
    if (scale < 1.0) {
        scale = tabBarController.view.window.windowScene.screen.scale;
    }
    return scale < 1.0 ? 3.0 : scale;
}

static UIImage *biliRenderTintedBitmap(UIImage *sourceImage, UIColor *tintColor, CGFloat scale) {
    if (!sourceImage || sourceImage.size.width <= 0.0 || sourceImage.size.height <= 0.0 ||
        scale < 1.0) {
        return nil;
    }

    UIImage *tinted = [[sourceImage imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]
                       imageWithTintColor:tintColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    CGSize canvasSize = CGSizeMake(24.0, 24.0);
    CGFloat boxSize = 22.0;
    CGSize imageBoxSize = CGSizeMake(boxSize, boxSize);
    CGFloat imageScale = MIN(imageBoxSize.width / tinted.size.width, imageBoxSize.height / tinted.size.height);
    CGSize imageSize = CGSizeMake(tinted.size.width * imageScale, tinted.size.height * imageScale);
    CGRect drawRect = CGRectMake((canvasSize.width - imageSize.width) / 2.0,
                                 (canvasSize.height - imageSize.height) / 2.0,
                                 imageSize.width, imageSize.height);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    format.scale = scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:canvasSize format:format];
    UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        (void)context;
        [tinted drawInRect:drawRect];
    }];
    UIImage *scaled = rendered.CGImage
        ? [UIImage imageWithCGImage:rendered.CGImage scale:scale orientation:UIImageOrientationUp]
        : rendered;
    return [scaled imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static void biliRebuildMessageIcons(UIImage *sourceOutline) {
    CGFloat scale = biliDisplayScale(gMainTabBarController);
    gMsgUnselectedLightIcon = biliRenderTintedBitmap(sourceOutline, [UIColor colorWithRed:0x61 / 255.0
                                                                                     green:0x66 / 255.0
                                                                                      blue:0x6D / 255.0
                                                                                     alpha:1.0], scale);
    gMsgUnselectedDarkIcon = biliRenderTintedBitmap(sourceOutline, [UIColor colorWithRed:0x78 / 255.0
                                                                                    green:0x7D / 255.0
                                                                                     blue:0x84 / 255.0
                                                                                    alpha:1.0], scale);
    gMsgSelectedIcon = biliRenderTintedBitmap(sourceOutline, [UIColor colorWithRed:0xFB / 255.0
                                                                              green:0x72 / 255.0
                                                                               blue:0x99 / 255.0
                                                                              alpha:1.0], scale);
}

static void biliEnsureMessageImagePair(void) {
    if (gMsgUnselectedLightIcon && gMsgUnselectedDarkIcon && gMsgSelectedIcon) {
        return;
    }
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightRegular];
    UIImage *fallbackImage = [UIImage systemImageNamed:@"envelope" withConfiguration:configuration];
    biliRebuildMessageIcons(gCapturedEnvelopeImage ?: fallbackImage);
}

static void biliUpdateMessageTabImage(UITabBarController *tabBarController, BOOL selected) {
    biliEnsureMessageImagePair();
    UIImage *unselected = tabBarController.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
        ? gMsgUnselectedDarkIcon : gMsgUnselectedLightIcon;
    if (!unselected) {
        unselected = gMsgUnselectedLightIcon ?: gMsgUnselectedDarkIcon;
    }
    UIImage *image = selected ? gMsgSelectedIcon : unselected;
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    SEL setImageSelector = NSSelectorFromString(@"setImage:");
    if ([messageTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(messageTab, setImageSelector, image);
    }

    UIViewController *messageController = objc_getAssociatedObject(tabBarController, &kMessageControllerKey);
    UITabBarItem *item = messageController.tabBarItem;
    item.image = image;
    item.selectedImage = gMsgSelectedIcon;
}

static void biliApplyMessageIconsToTabBarController(UITabBarController *tabBarController) {
    if (!tabBarController) {
        return;
    }
    biliEnsureMessageImagePair();
    UIImage *unselected = tabBarController.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
        ? gMsgUnselectedDarkIcon : gMsgUnselectedLightIcon;
    if (!unselected) {
        unselected = gMsgUnselectedLightIcon ?: gMsgUnselectedDarkIcon;
    }

    UIViewController *messageController = objc_getAssociatedObject(tabBarController, &kMessageControllerKey);
    messageController.tabBarItem.image = unselected;
    messageController.tabBarItem.selectedImage = gMsgSelectedIcon;
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    SEL setImageSelector = NSSelectorFromString(@"setImage:");
    if ([messageTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(messageTab, setImageSelector, unselected);
    }
    id selectedTab = nil;
    SEL selectedTabSelector = NSSelectorFromString(@"selectedTab");
    if ([tabBarController respondsToSelector:selectedTabSelector]) {
        selectedTab = ((id (*)(id, SEL))objc_msgSend)(tabBarController, selectedTabSelector);
    }
    BOOL messageSelected = messageTab && (selectedTab == messageTab ||
        (!selectedTab && tabBarController.selectedViewController == messageController));
    if (messageSelected) {
        biliUpdateMessageTabImage(tabBarController, YES);
    }
    gLastAppliedStyle = tabBarController.traitCollection.userInterfaceStyle;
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
    return [[searchTabClass alloc] initWithViewControllerProvider:^UIViewController *(__kindof UITab *tab) {
        (void)tab;
        return [UIViewController new];
    }];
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
    gMainTabBarController = tabBarController;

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

        NSMutableArray<UIViewController *> *regularControllers = [NSMutableArray arrayWithObjects:homeController, nil];
        if (dynamicController) {
            [regularControllers addObject:dynamicController];
        }
        [regularControllers addObject:messageController];
        [regularControllers addObject:mineController];

        objc_setAssociatedObject(tabBarController, &kRebuildingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try {
            biliOriginalOrRebuildTabs(tabBarController, selector, regularControllers, animated);
            biliAttachDelegateProxy(tabBarController);
            biliEnsureMessageImagePair();

            NSMutableArray *newTabs = [NSMutableArray array];
            UITab *homeTab = biliCreateTab(tabClass, @"首页", biliTabImage(homeController, @"house"),
                                          @"bili.glass.tab.home", homeController);
            if (homeTab) {
                [newTabs addObject:homeTab];
            }
            UITab *dynamicTab = nil;
            if (dynamicController) {
                dynamicTab = biliCreateTab(tabClass, @"动态", biliTabImage(dynamicController, @"sparkles"),
                                           @"bili.glass.tab.dynamic", dynamicController);
                if (dynamicTab) {
                    [newTabs addObject:dynamicTab];
                }
            }

            UITab *messageTab = biliCreateTab(tabClass, @"消息", gMsgUnselectedLightIcon,
                                              messageFallback ? @"bili.glass.tab.message.fallback" : @"bili.glass.tab.message",
                                              messageController);
            if (messageTab) {
                [newTabs addObject:messageTab];
            }

            UITab *mineTab = biliCreateTab(tabClass, @"我的", biliTabImage(mineController, @"person"),
                                          @"bili.glass.tab.mine", mineController);
            if (mineTab) {
                [newTabs addObject:mineTab];
            }
            UISearchTab *searchTab = biliCreateSearchTab(searchTabClass);
            if (searchTab) {
                [newTabs addObject:searchTab];
            }
            if (!homeTab || !messageTab || !mineTab || !searchTab || (dynamicController && !dynamicTab)) {
                return;
            }

            objc_setAssociatedObject(tabBarController, &kMessageTabKey, messageTab, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ((void (*)(id, SEL, id))objc_msgSend)(tabBarController, setTabsSelector, newTabs);
            biliApplyMessageIconsToTabBarController(tabBarController);
            biliUpdateMessageTabImage(tabBarController, NO);

            tabBarController.selectedTab = homeTab;
            UIView *homeView = homeController.view;
            if (!tabBarController.selectedViewController || !homeView.window || CGRectIsEmpty(homeView.bounds)) {
                [homeView setNeedsLayout];
            }

            if (!objc_getAssociatedObject(tabBarController, &kInitialHomeSelectionVerificationScheduledKey)) {
                objc_setAssociatedObject(tabBarController, &kInitialHomeSelectionVerificationScheduledKey, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                __weak UITabBarController *weakTabBarController = tabBarController;
                dispatch_async(dispatch_get_main_queue(), ^{
                    UITabBarController *controller = weakTabBarController;
                    if (controller && controller.selectedTab != homeTab) {
                        controller.selectedTab = homeTab;
                        UIView *view = homeController.view;
                        if (!controller.selectedViewController || !view.window || CGRectIsEmpty(view.bounds)) {
                            [view setNeedsLayout];
                        }
                    }
                });
            }
        } @finally {
            objc_setAssociatedObject(tabBarController, &kRebuildingKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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

static BOOL biliImageHasTransparentCorners(UIImage *image) {
    if (!image.CGImage) {
        return NO;
    }

    uint8_t pixelData[4 * 4 * 4] = {0};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) {
        return NO;
    }
    CGContextRef bitmapContext = CGBitmapContextCreate(pixelData, 4, 4, 8, 4 * 4, colorSpace,
                                                        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!bitmapContext) {
        return NO;
    }

    UIGraphicsPushContext(bitmapContext);
    [image drawInRect:CGRectMake(0.0, 0.0, 4.0, 4.0)];
    UIGraphicsPopContext();
    CGContextRelease(bitmapContext);

    const NSUInteger cornerOffsets[] = {3, (3 * 4) + 3, (12 * 4) + 3, (15 * 4) + 3};
    for (NSUInteger index = 0; index < sizeof(cornerOffsets) / sizeof(cornerOffsets[0]); index++) {
        if (pixelData[cornerOffsets[index]] >= 250) {
            return NO;
        }
    }
    return YES;
}

static void biliFindEnvelopeCandidates(UIView *view, UIView *coordinateView, UIImageView **bestMatch,
                                      CGFloat *bestMidX, CGFloat *bestMinY) {
    if (!view || view.hidden || view.alpha <= 0.01) {
        return;
    }

    if ([view isKindOfClass:[UIImageView class]]) {
        UIImageView *imageView = (UIImageView *)view;
        CGSize imageSize = imageView.image.size;
        if (imageView.image && imageView.image.renderingMode == UIImageRenderingModeAlwaysTemplate &&
            imageSize.width >= 18.0 && imageSize.width <= 26.0 &&
            imageSize.height >= 18.0 && imageSize.height <= 26.0 &&
            biliImageHasTransparentCorners(imageView.image)) {
            CGRect rect = [imageView convertRect:imageView.bounds toView:coordinateView];
            CGFloat midX = CGRectGetMidX(rect);
            CGFloat minY = CGRectGetMinY(rect);
            CGFloat maxY = CGRectGetMaxY(rect);
            CGFloat safeTop = coordinateView.safeAreaInsets.top;
            if (midX > coordinateView.bounds.size.width * 0.78 &&
                minY >= safeTop - 8.0 && maxY <= safeTop + 56.0 &&
                (midX > *bestMidX || (midX == *bestMidX && minY < *bestMinY))) {
                *bestMatch = imageView;
                *bestMidX = midX;
                *bestMinY = minY;
            }
        }
    }

    for (UIView *subview in view.subviews) {
        biliFindEnvelopeCandidates(subview, coordinateView, bestMatch, bestMidX, bestMinY);
    }
}

static void biliCaptureNativeEnvelopeImage(UIViewController *viewController) {
    if (gCapturedEnvelopeImage) {
        return;
    }
    NSString *className = NSStringFromClass([viewController class]);
    if ([className rangeOfString:@"HomeViewController"].location == NSNotFound) {
        return;
    }

    UIView *homeView = viewController.view;
    UIImageView *bestMatch = nil;
    CGFloat bestMidX = -CGFLOAT_MAX;
    CGFloat bestMinY = CGFLOAT_MAX;
    biliFindEnvelopeCandidates(homeView, homeView, &bestMatch, &bestMidX, &bestMinY);
    biliFindEnvelopeCandidates(viewController.navigationController.navigationBar, homeView,
                               &bestMatch, &bestMidX, &bestMinY);
    if (!bestMatch) {
        return;
    }

    UITabBarController *tabBarController = viewController.tabBarController;
    Class mainTabBarClass = NSClassFromString(kBiliMainTabBarClass);
    if (tabBarController && mainTabBarClass && [tabBarController isKindOfClass:mainTabBarClass]) {
        gMainTabBarController = tabBarController;
    }
    gCapturedEnvelopeImage = [bestMatch.image copy];
    biliRebuildMessageIcons(gCapturedEnvelopeImage);
    if (tabBarController && mainTabBarClass && [tabBarController isKindOfClass:mainTabBarClass]) {
        biliApplyMessageIconsToTabBarController(tabBarController);
        UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
        id selectedTab = nil;
        SEL selectedTabSelector = NSSelectorFromString(@"selectedTab");
        if ([tabBarController respondsToSelector:selectedTabSelector]) {
            selectedTab = ((id (*)(id, SEL))objc_msgSend)(tabBarController, selectedTabSelector);
        }
        BOOL messageSelected = messageTab && (selectedTab == messageTab ||
            (!selectedTab && tabBarController.selectedViewController ==
                objc_getAssociatedObject(tabBarController, &kMessageControllerKey)));
        biliUpdateMessageTabImage(tabBarController, messageSelected);
    }
}

static void biliHookViewDidLayoutSubviews(UIViewController *viewController, SEL selector) {
    biliOriginalViewDidLayoutSubviews(viewController, selector);
    biliCaptureNativeEnvelopeImage(viewController);
}

static void biliHookViewDidAppear(UIViewController *viewController, SEL selector, BOOL animated) {
    biliOriginalViewDidAppear(viewController, selector, animated);
    biliCaptureNativeEnvelopeImage(viewController);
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
    UIUserInterfaceStyle style = gMainTabBarController.traitCollection.userInterfaceStyle;
    if (gMainTabBarController && style != gLastAppliedStyle) {
        biliApplyMessageIconsToTabBarController(gMainTabBarController);
    }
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
    biliSwizzleInstanceMethod([UIViewController class], @selector(viewDidLayoutSubviews),
                              (IMP)biliHookViewDidLayoutSubviews, (IMP *)&biliOriginalViewDidLayoutSubviews);
    biliSwizzleInstanceMethod([UIViewController class], @selector(viewDidAppear:),
                              (IMP)biliHookViewDidAppear, (IMP *)&biliOriginalViewDidAppear);
    biliSwizzleInstanceMethod([UITabBar class], @selector(layoutSubviews),
                              (IMP)biliHookLayoutSubviews, (IMP *)&biliOriginalLayoutSubviews);
}

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdint.h>
#include <stdlib.h>

#if __IPHONE_OS_VERSION_MAX_ALLOWED < 180000
@interface UITab : NSObject
- (instancetype)initWithTitle:(NSString *)title
                        image:(UIImage *)image
                   identifier:(NSString *)identifier
       viewControllerProvider:(UIViewController * _Nullable (^)(void))viewControllerProvider;
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, strong, nullable) UIImage *image;
@property (nonatomic, strong, readonly) UIViewController *viewController API_AVAILABLE(ios(18.0));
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
static char kSearchTabKey;
static char kSearchVCKey;
static char kMineVCKey;
static char kMessageFallbackKey;
static char kInitialHomeSelectionVerificationScheduledKey;
static char kIsInjectedMsgRootKey;
static char kForceShowTabBarKey;
static char kGlassEffectUpdatedKey;
static char kHomeVCKey;
static char kDynamicVCKey;

static UIImage *gCapturedEnvelopeImage;
static UIImage *gMsgUnselectedIcon = nil;
static UIImage *gMsgSelectedIcon = nil;
static UIImage *gSearchUnselectedIcon = nil;
static UIImage *gSearchSelectedIcon = nil;
static UITabBarController *gMainTabBarController;
static UIUserInterfaceStyle gLastAppliedStyle = UIUserInterfaceStyleUnspecified;
static NSTimeInterval gLastMsgRouteTriggerTime = 0;
static BOOL gDidSelectItemFiredForCurrentTap = NO;
static BOOL gIsReplayingDidSelectItem = NO;

static void (*biliOriginalSetDelegate)(UITabBarController *, SEL, id);
static void (*biliOriginalSetViewControllers)(UITabBarController *, SEL, NSArray<UIViewController *> *, BOOL);
static void (*biliOriginalViewWillAppear)(UIViewController *, SEL, BOOL);
static void (*biliOriginalViewDidLayoutSubviews)(UIViewController *, SEL);
static void (*biliOriginalViewDidAppear)(UIViewController *, SEL, BOOL);
static void (*biliOriginalLayoutSubviews)(UITabBar *, SEL);
static void (*biliOriginalPushViewController)(UINavigationController *, SEL, UIViewController *, BOOL);
static BOOL (*biliOriginalHidesBottomBarWhenPushed)(UIViewController *, SEL);
static void (*biliOriginalSetHidesBottomBarWhenPushed)(UIViewController *, SEL, BOOL);
static void (*biliOriginalTabBarDidSelectItem)(UITabBarController *, SEL, UITabBar *, UITabBarItem *);

static BOOL biliOpenRouteURL(NSString *urlString);
static void biliTriggerFallbackMessageRoute(void);
static void triggerBiliSearch(UITabBarController *tabBarController);
static void biliUpdateMessageTabImage(UITabBarController *tabBarController, BOOL selected);
static void biliApplyMessageIconsToTabBarController(UITabBarController *tabBarController);
static UIViewController *biliViewControllerForTab(UITabBarController *tbc, UITab *tab) API_AVAILABLE(ios(18.0));

@interface BiliWeakObjectBox : NSObject
@property (nonatomic, weak) id object;
@end

@implementation BiliWeakObjectBox
@end

static UIViewController *biliViewControllerForTab(UITabBarController *tbc, UITab *tab) API_AVAILABLE(ios(18.0)) {
    UIViewController *viewController = tab.viewController;
    if (viewController) {
        return viewController;
    }

    NSString *identifier = tab.identifier;
    if ([identifier isEqualToString:@"bili.glass.tab.home"]) {
        return objc_getAssociatedObject(tbc, &kHomeVCKey);
    }
    if ([identifier isEqualToString:@"bili.glass.tab.dynamic"]) {
        return objc_getAssociatedObject(tbc, &kDynamicVCKey);
    }
    if ([identifier isEqualToString:@"bili.glass.tab.message"]) {
        return objc_getAssociatedObject(tbc, &kMessageControllerKey);
    }
    if ([identifier isEqualToString:@"bili.glass.tab.mine"]) {
        BiliWeakObjectBox *mineBox = objc_getAssociatedObject(tbc, &kMineVCKey);
        return mineBox.object;
    }
    return nil;
}

@interface BiliTabDelegateProxy : NSObject <UITabBarControllerDelegate>
@property (nonatomic, weak) id<UITabBarControllerDelegate> originalDelegate;
@property (nonatomic, assign) NSUInteger tapSequence;
@property (nonatomic, assign) NSUInteger handledDidSelectSequence;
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

- (BOOL)tabBarController:(UITabBarController *)tabBarController
       shouldSelectTab:(UITab *)tab API_AVAILABLE(ios(18.0)) {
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
            biliTriggerFallbackMessageRoute();
        });
        return NO;
    }

    id<UITabBarControllerDelegate> orig = self.originalDelegate;
    UIViewController *targetVC = biliViewControllerForTab(tabBarController, tab);
    BOOL isReselect = (tab == tabBarController.selectedTab);
    NSUInteger seq = ++self.tapSequence;
    gDidSelectItemFiredForCurrentTap = NO;

    BOOL shouldSelect = YES;
    SEL shouldSelectTabSelector = @selector(tabBarController:shouldSelectTab:);
    SEL shouldSelectViewControllerSelector = @selector(tabBarController:shouldSelectViewController:);
    if ([orig respondsToSelector:shouldSelectTabSelector]) {
        shouldSelect = ((BOOL (*)(id, SEL, UITabBarController *, id))objc_msgSend)(
            orig, shouldSelectTabSelector, tabBarController, tab);
    } else if ([orig respondsToSelector:shouldSelectViewControllerSelector]) {
        shouldSelect = ((BOOL (*)(id, SEL, UITabBarController *, UIViewController *))objc_msgSend)(
            orig, shouldSelectViewControllerSelector, tabBarController, targetVC);
    }

    if (shouldSelect && isReselect && targetVC) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.handledDidSelectSequence == seq) {
                return;
            }
            self.handledDidSelectSequence = seq;

            SEL didSelectViewControllerSelector = @selector(tabBarController:didSelectViewController:);
            if ([orig respondsToSelector:didSelectViewControllerSelector]) {
                ((void (*)(id, SEL, UITabBarController *, UIViewController *))objc_msgSend)(
                    orig, didSelectViewControllerSelector, tabBarController, targetVC);
                return;
            }

            SEL didSelectItemSelector = @selector(tabBar:didSelectItem:);
            Method baseMethod = class_getInstanceMethod([UITabBarController class], didSelectItemSelector);
            Method controllerMethod = class_getInstanceMethod(object_getClass(tabBarController), didSelectItemSelector);
            BOOL overridesDidSelectItem = controllerMethod && baseMethod &&
                method_getImplementation(controllerMethod) != method_getImplementation(baseMethod);
            if (!gDidSelectItemFiredForCurrentTap && overridesDidSelectItem && !gIsReplayingDidSelectItem) {
                UITabBarItem *selectedItem = tabBarController.tabBar.selectedItem ?: targetVC.tabBarItem;
                gIsReplayingDidSelectItem = YES;
                @try {
                    ((void (*)(id, SEL, UITabBar *, UITabBarItem *))objc_msgSend)(
                        tabBarController, didSelectItemSelector, tabBarController.tabBar, selectedItem);
                } @catch (__unused NSException *exception) {
                } @finally {
                    gIsReplayingDidSelectItem = NO;
                }
            }
        });
    }
    return shouldSelect;
}

- (void)tabBarController:(UITabBarController *)tabBarController
            didSelectTab:(UITab *)selectedTab
             previousTab:(UITab *)previousTab API_AVAILABLE(ios(18.0)) {
    self.handledDidSelectSequence = self.tapSequence;
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    BOOL isMessageTab = messageTab && selectedTab == messageTab;
    biliUpdateMessageTabImage(tabBarController, isMessageTab);

    id<UITabBarControllerDelegate> orig = self.originalDelegate;
    SEL didSelectTabSelector = NSSelectorFromString(@"tabBarController:didSelectTab:previousTab:");
    if ([orig respondsToSelector:didSelectTabSelector]) {
        ((void (*)(id, SEL, UITabBarController *, id, id))objc_msgSend)(
            orig, didSelectTabSelector, tabBarController, selectedTab, previousTab);
    } else if ([orig respondsToSelector:@selector(tabBarController:didSelectViewController:)]) {
        UIViewController *viewController = biliViewControllerForTab(tabBarController, selectedTab);
        ((void (*)(id, SEL, UITabBarController *, UIViewController *))objc_msgSend)(
            orig, @selector(tabBarController:didSelectViewController:), tabBarController, viewController);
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

static void biliTriggerFallbackMessageRoute(void) {
    for (NSString *url in kBiliMessageURLs) {
        gLastMsgRouteTriggerTime = [NSDate timeIntervalSinceReferenceDate];
        if (biliOpenRouteURL(url)) {
            break;
        }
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

static CGImageRef biliCreateNormalizedRGBA8Image(UIImage *image, uint8_t **outPixelData) {
    if (outPixelData) {
        *outPixelData = NULL;
    }
    if (!image.CGImage) {
        return NULL;
    }

    size_t width = CGImageGetWidth(image.CGImage);
    size_t height = CGImageGetHeight(image.CGImage);
    if (width == 0 || height == 0 || width > SIZE_MAX / 4 / height) {
        return NULL;
    }
    size_t bytesPerRow = width * 4;
    uint8_t *pixelData = calloc(height, bytesPerRow);
    if (!pixelData) {
        return NULL;
    }
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) {
        free(pixelData);
        return NULL;
    }
    CGContextRef bitmapContext = CGBitmapContextCreate(pixelData, width, height, 8, bytesPerRow, colorSpace,
                                                        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (!bitmapContext) {
        free(pixelData);
        return NULL;
    }
    CGContextDrawImage(bitmapContext, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height), image.CGImage);
    CGImageRef normalizedImage = CGBitmapContextCreateImage(bitmapContext);
    CGContextRelease(bitmapContext);
    if (!normalizedImage) {
        free(pixelData);
        return NULL;
    }
    if (outPixelData) {
        *outPixelData = pixelData;
    } else {
        free(pixelData);
    }
    return normalizedImage;
}

static void biliInspectIcon(UIImage *image, CGRect *outTrimPixelRect, CGSize *outVisiblePointSize,
                            UIColor **outSampledColor) {
    if (outTrimPixelRect) {
        *outTrimPixelRect = CGRectZero;
    }
    if (outVisiblePointSize) {
        *outVisiblePointSize = CGSizeZero;
    }
    if (outSampledColor) {
        *outSampledColor = nil;
    }

    uint8_t *pixelData = NULL;
    CGImageRef normalizedImage = biliCreateNormalizedRGBA8Image(image, &pixelData);
    if (!normalizedImage || !pixelData) {
        if (normalizedImage) {
            CGImageRelease(normalizedImage);
        }
        return;
    }

    size_t width = CGImageGetWidth(normalizedImage);
    size_t height = CGImageGetHeight(normalizedImage);
    size_t minX = width;
    size_t minY = height;
    size_t maxX = 0;
    size_t maxY = 0;
    uint8_t maxAlpha = 0;
    BOOL hasVisiblePixel = NO;
    for (size_t y = 0; y < height; y++) {
        for (size_t x = 0; x < width; x++) {
            uint8_t alpha = pixelData[(y * width + x) * 4 + 3];
            maxAlpha = MAX(maxAlpha, alpha);
            if (alpha > 16) {
                hasVisiblePixel = YES;
                minX = MIN(minX, x);
                minY = MIN(minY, y);
                maxX = MAX(maxX, x);
                maxY = MAX(maxY, y);
            }
        }
    }

    if (hasVisiblePixel) {
        CGRect trimRect = CGRectMake((CGFloat)minX, (CGFloat)minY,
                                     (CGFloat)(maxX - minX + 1), (CGFloat)(maxY - minY + 1));
        if (outTrimPixelRect) {
            *outTrimPixelRect = trimRect;
        }
        CGFloat imageScale = image.scale > 0.0 ? image.scale : 1.0;
        if (outVisiblePointSize) {
            *outVisiblePointSize = CGSizeMake(trimRect.size.width / imageScale,
                                              trimRect.size.height / imageScale);
        }
    }

    if (outSampledColor && image.renderingMode != UIImageRenderingModeAlwaysTemplate && maxAlpha >= 64) {
        CGFloat redTotal = 0.0;
        CGFloat greenTotal = 0.0;
        CGFloat blueTotal = 0.0;
        CGFloat alphaTotal = 0.0;
        NSUInteger sampleCount = 0;
        CGFloat alphaThreshold = (CGFloat)maxAlpha * 0.85;
        for (size_t y = 0; y < height; y++) {
            for (size_t x = 0; x < width; x++) {
                const uint8_t *pixel = &pixelData[(y * width + x) * 4];
                uint8_t alpha = pixel[3];
                if ((CGFloat)alpha < alphaThreshold || alpha == 0) {
                    continue;
                }
                redTotal += MIN(255.0, (CGFloat)pixel[0] * 255.0 / (CGFloat)alpha);
                greenTotal += MIN(255.0, (CGFloat)pixel[1] * 255.0 / (CGFloat)alpha);
                blueTotal += MIN(255.0, (CGFloat)pixel[2] * 255.0 / (CGFloat)alpha);
                alphaTotal += alpha;
                sampleCount++;
            }
        }
        if (sampleCount > 0) {
            CGFloat divisor = (CGFloat)sampleCount;
            *outSampledColor = [UIColor colorWithRed:redTotal / divisor / 255.0
                                               green:greenTotal / divisor / 255.0
                                                blue:blueTotal / divisor / 255.0
                                               alpha:alphaTotal / divisor / 255.0];
        }
    }
    CGImageRelease(normalizedImage);
    free(pixelData);
}

static UIImage *biliRenderMatchedIcon(UIImage *source, UIColor *tintColor, CGSize canvasPt,
                                      CGFloat targetWidthPt, CGFloat scale) {
    if (!source.CGImage || !tintColor || canvasPt.width <= 0.0 || canvasPt.height <= 0.0 ||
        targetWidthPt <= 0.0 || scale <= 0.0) {
        return nil;
    }

    CGRect trimRect = CGRectZero;
    biliInspectIcon(source, &trimRect, NULL, NULL);
    if (CGRectIsEmpty(trimRect)) {
        return nil;
    }
    CGImageRef normalizedImage = biliCreateNormalizedRGBA8Image(source, NULL);
    if (!normalizedImage) {
        return nil;
    }
    CGImageRef croppedImage = CGImageCreateWithImageInRect(normalizedImage, trimRect);
    CGImageRelease(normalizedImage);
    if (!croppedImage) {
        return nil;
    }

    CGFloat drawWidth = targetWidthPt;
    CGFloat drawHeight = drawWidth * (trimRect.size.height / trimRect.size.width);
    CGFloat maxHeight = canvasPt.height;
    if (drawHeight > maxHeight) {
        CGFloat ratio = maxHeight / drawHeight;
        drawWidth *= ratio;
        drawHeight *= ratio;
    }
    CGRect drawRect = CGRectMake((canvasPt.width - drawWidth) / 2.0,
                                 (canvasPt.height - drawHeight) / 2.0,
                                 drawWidth, drawHeight);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    format.scale = scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:canvasPt format:format];
    UIImage *croppedMask = [UIImage imageWithCGImage:croppedImage scale:1.0 orientation:UIImageOrientationUp];
    UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [croppedMask drawInRect:drawRect];
        [tintColor setFill];
        UIRectFillUsingBlendMode(drawRect, kCGBlendModeSourceIn);
    }];
    CGImageRelease(croppedImage);
    if (!rendered.CGImage) {
        return nil;
    }
    UIImage *scaled = [UIImage imageWithCGImage:rendered.CGImage scale:scale orientation:UIImageOrientationUp];
    return [scaled imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIColor *biliFallbackColor(CGFloat red, CGFloat green, CGFloat blue) {
    return [UIColor colorWithRed:red / 255.0 green:green / 255.0 blue:blue / 255.0 alpha:1.0];
}

static UIImage *biliResolveTabImage(UIImage *image, UITabBarController *tabBarController) {
    UIImageAsset *asset = image.imageAsset;
    return asset ? [asset imageWithTraitCollection:tabBarController.traitCollection] : image;
}

static UIViewController *biliGetOrCreateSearchViewController(UITabBarController *tabBarController) {
    if (!tabBarController) {
        return nil;
    }
    UIViewController *searchController = objc_getAssociatedObject(tabBarController, &kSearchVCKey);
    if (!searchController) {
        searchController = [UIViewController new];
        objc_setAssociatedObject(tabBarController, &kSearchVCKey, searchController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return searchController;
}

static void biliRebuildMatchedIcons(UITabBarController *tabBarController, UIImage *sourceOutline) {
    if (!tabBarController) {
        return;
    }
    CGFloat scale = biliDisplayScale(tabBarController);
    UIViewController *homeController = tabBarController.viewControllers.firstObject;
    UIImage *homeImage = biliResolveTabImage(homeController.tabBarItem.image, tabBarController);
    BiliWeakObjectBox *mineBox = objc_getAssociatedObject(tabBarController, &kMineVCKey);
    UIViewController *mineController = mineBox.object;
    UIImage *mineImg = biliResolveTabImage(mineController.tabBarItem.image, tabBarController);
    CGSize canvasPt = mineImg.size;
    CGFloat mineVisibleWidth = 0.0;
    UIColor *unselectedColor = tabBarController.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
        ? biliFallbackColor(0x75, 0x75, 0x78) : biliFallbackColor(0x61, 0x66, 0x6D);
    UIColor *selectedColor = [UIColor colorWithRed:0xFB/255.0 green:0x72/255.0
                                               blue:0x99/255.0 alpha:1.0];
    if (homeImage) {
        UIColor *sampledUnselectedColor = nil;
        biliInspectIcon(homeImage, NULL, NULL, &sampledUnselectedColor);
        if (sampledUnselectedColor) {
            unselectedColor = sampledUnselectedColor;
        }
    }
    if (mineImg) {
        CGSize mineVisibleSize = CGSizeZero;
        biliInspectIcon(mineImg, NULL, &mineVisibleSize, NULL);
        mineVisibleWidth = mineVisibleSize.width;
    }

    UIImageSymbolConfiguration *envelopeConfiguration =
        [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightRegular];
    UIImage *fallbackEnvelope = [UIImage systemImageNamed:@"envelope" withConfiguration:envelopeConfiguration];
    UIImage *envelopeSource = sourceOutline ?: fallbackEnvelope;
    UIImageSymbolConfiguration *searchConfiguration =
        [UIImageSymbolConfiguration configurationWithPointSize:22.0 weight:UIImageSymbolWeightMedium];
    UIImage *searchSource = [UIImage systemImageNamed:@"magnifyingglass" withConfiguration:searchConfiguration];
    gMsgUnselectedIcon = biliRenderMatchedIcon(envelopeSource, unselectedColor, canvasPt, mineVisibleWidth, scale);
    gMsgSelectedIcon = biliRenderMatchedIcon(envelopeSource, selectedColor, canvasPt, mineVisibleWidth, scale);
    gSearchUnselectedIcon = biliRenderMatchedIcon(searchSource, unselectedColor, canvasPt,
                                                  mineVisibleWidth * 0.90, scale);
    gSearchSelectedIcon = biliRenderMatchedIcon(searchSource, selectedColor, canvasPt,
                                                mineVisibleWidth * 0.90, scale);
}

static void biliUpdateMessageTabImage(UITabBarController *tabBarController, BOOL selected) {
    UIImage *image = selected ? gMsgSelectedIcon : gMsgUnselectedIcon;
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    SEL setImageSelector = NSSelectorFromString(@"setImage:");
    if ([messageTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(messageTab, setImageSelector, image);
    }

    UIViewController *messageController = objc_getAssociatedObject(tabBarController, &kMessageControllerKey);
    UITabBarItem *item = messageController.tabBarItem;
    item.image = gMsgUnselectedIcon;
    item.selectedImage = gMsgSelectedIcon;
}

static void biliApplyMessageIconsToTabBarController(UITabBarController *tabBarController) {
    if (!tabBarController) {
        return;
    }
    biliRebuildMatchedIcons(tabBarController, gCapturedEnvelopeImage);

    UIViewController *messageController = objc_getAssociatedObject(tabBarController, &kMessageControllerKey);
    messageController.tabBarItem.image = gMsgUnselectedIcon;
    messageController.tabBarItem.selectedImage = gMsgSelectedIcon;
    UIViewController *searchController = objc_getAssociatedObject(tabBarController, &kSearchVCKey);
    searchController.tabBarItem.image = gSearchUnselectedIcon;
    searchController.tabBarItem.selectedImage = gSearchSelectedIcon;
    UITab *messageTab = objc_getAssociatedObject(tabBarController, &kMessageTabKey);
    SEL setImageSelector = NSSelectorFromString(@"setImage:");
    if ([messageTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(messageTab, setImageSelector, gMsgUnselectedIcon);
    }
    UITab *searchTab = objc_getAssociatedObject(tabBarController, &kSearchTabKey);
    if ([searchTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(searchTab, setImageSelector, gSearchUnselectedIcon);
    }
    id selectedTab = nil;
    SEL selectedTabSelector = NSSelectorFromString(@"selectedTab");
    if ([tabBarController respondsToSelector:selectedTabSelector]) {
        selectedTab = ((id (*)(id, SEL))objc_msgSend)(tabBarController, selectedTabSelector);
    }
    BOOL messageSelected = messageTab && (selectedTab == messageTab ||
        (!selectedTab && tabBarController.selectedViewController == messageController));
    if ([messageTab respondsToSelector:setImageSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(messageTab, setImageSelector,
                                              messageSelected ? gMsgSelectedIcon : gMsgUnselectedIcon);
    }
    NSArray<UITabBarItem *> *items = tabBarController.tabBar.items;
    for (NSUInteger index = 0; index < items.count; index++) {
        UITabBarItem *item = items[index];
        BOOL isMessageItem = item == messageController.tabBarItem ||
            [item.title isEqualToString:@"消息"];
        BOOL isSearchItem = index == items.count - 1 ||
            [item.title isEqualToString:@"搜索"] || [item.title isEqualToString:@"Search"];
        if (isMessageItem) {
            item.image = gMsgUnselectedIcon;
            item.selectedImage = gMsgSelectedIcon;
        } else if (isSearchItem) {
            item.image = gSearchUnselectedIcon;
            item.selectedImage = gSearchSelectedIcon;
        }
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
        objc_setAssociatedObject(messageRoot, &kForceShowTabBarKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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

static UISearchTab *biliCreateSearchTab(Class searchTabClass,
                                        UITabBarController *tabBarController) API_AVAILABLE(ios(18.0)) {
    __weak UITabBarController *weakTabBarController = tabBarController;
    return [[searchTabClass alloc] initWithViewControllerProvider:^UIViewController *(__kindof UITab *tab) {
        (void)tab;
        return biliGetOrCreateSearchViewController(weakTabBarController);
    }];
}

static BOOL biliShouldForceShowTabBar(UIViewController *viewController) {
    return [objc_getAssociatedObject(viewController, &kIsInjectedMsgRootKey) boolValue] ||
        [objc_getAssociatedObject(viewController, &kForceShowTabBarKey) boolValue];
}

static void biliRestoreTabBarVisibility(UIViewController *viewController) {
    UITabBarController *tabBarController = viewController.tabBarController ?: gMainTabBarController;
    if (!tabBarController) {
        return;
    }
    tabBarController.tabBar.hidden = NO;
    tabBarController.tabBar.alpha = 1.0;
    SEL setTabBarHiddenSelector = NSSelectorFromString(@"setTabBarHidden:animated:");
    if (@available(iOS 18.0, *)) {
        if ([tabBarController respondsToSelector:setTabBarHiddenSelector]) {
            ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(tabBarController, setTabBarHiddenSelector, NO, NO);
        }
    }
}

static void biliHookPushViewController(UINavigationController *navigationController, SEL selector,
                                       UIViewController *viewController, BOOL animated) {
    if ([NSDate timeIntervalSinceReferenceDate] - gLastMsgRouteTriggerTime < 1.5) {
        objc_setAssociatedObject(viewController, &kForceShowTabBarKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gLastMsgRouteTriggerTime = 0;
        viewController.hidesBottomBarWhenPushed = NO;
    }
    biliOriginalPushViewController(navigationController, selector, viewController, animated);
}

static BOOL biliHookHidesBottomBarWhenPushed(UIViewController *viewController, SEL selector) {
    if (biliShouldForceShowTabBar(viewController)) {
        return NO;
    }
    return biliOriginalHidesBottomBarWhenPushed(viewController, selector);
}

static void biliHookSetHidesBottomBarWhenPushed(UIViewController *viewController, SEL selector, BOOL hides) {
    if (biliShouldForceShowTabBar(viewController)) {
        hides = NO;
    }
    biliOriginalSetHidesBottomBarWhenPushed(viewController, selector, hides);
}

static void biliHookTabBarDidSelectItem(UITabBarController *tabBarController, SEL selector,
                                       UITabBar *tabBar, UITabBarItem *item) {
    gDidSelectItemFiredForCurrentTap = YES;
    biliOriginalTabBarDidSelectItem(tabBarController, selector, tabBar, item);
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
        objc_setAssociatedObject(tabBarController, &kHomeVCKey, homeController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(tabBarController, &kDynamicVCKey, dynamicController, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BiliWeakObjectBox *mineBox = objc_getAssociatedObject(tabBarController, &kMineVCKey);
        if (!mineBox) {
            mineBox = [BiliWeakObjectBox new];
            objc_setAssociatedObject(tabBarController, &kMineVCKey, mineBox, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        mineBox.object = mineController;
        BOOL messageFallback = NO;
        UIViewController *messageController = biliMessageControllerForTabBar(tabBarController, homeController, &messageFallback);
        UIViewController *searchController = biliGetOrCreateSearchViewController(tabBarController);
        searchController.tabBarItem.image = gSearchUnselectedIcon;
        searchController.tabBarItem.selectedImage = gSearchSelectedIcon;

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
            biliRebuildMatchedIcons(tabBarController, gCapturedEnvelopeImage);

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

            UITab *messageTab = biliCreateTab(tabClass, @"消息", gMsgUnselectedIcon,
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
            UISearchTab *searchTab = biliCreateSearchTab(searchTabClass, tabBarController);
            if (searchTab) {
                searchTab.image = gSearchUnselectedIcon;
                [newTabs addObject:searchTab];
            }
            if (!homeTab || !messageTab || !mineTab || !searchTab || (dynamicController && !dynamicTab)) {
                return;
            }

            objc_setAssociatedObject(tabBarController, &kMessageTabKey, messageTab, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(tabBarController, &kSearchTabKey, searchTab, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    if (biliShouldForceShowTabBar(viewController)) {
        biliRestoreTabBarVisibility(viewController);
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
    if (biliShouldForceShowTabBar(viewController)) {
        biliRestoreTabBarVisibility(viewController);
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
    UIUserInterfaceStyle style = gMainTabBarController.traitCollection.userInterfaceStyle;
    if (gMainTabBarController && style != gLastAppliedStyle) {
        biliApplyMessageIconsToTabBarController(gMainTabBarController);
    }
    NSArray<UITabBarItem *> *items = tabBar.items;
    UITabBarItem *lastItem = items.lastObject;
    if (gMainTabBarController && tabBar == gMainTabBarController.tabBar && lastItem && gSearchSelectedIcon &&
        lastItem.selectedImage != gSearchSelectedIcon) {
        lastItem.image = gSearchUnselectedIcon;
        lastItem.selectedImage = gSearchSelectedIcon;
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
    biliSwizzleInstanceMethod([UINavigationController class], @selector(pushViewController:animated:),
                              (IMP)biliHookPushViewController, (IMP *)&biliOriginalPushViewController);
    biliSwizzleInstanceMethod([UIViewController class], @selector(hidesBottomBarWhenPushed),
                              (IMP)biliHookHidesBottomBarWhenPushed, (IMP *)&biliOriginalHidesBottomBarWhenPushed);
    biliSwizzleInstanceMethod([UIViewController class], @selector(setHidesBottomBarWhenPushed:),
                              (IMP)biliHookSetHidesBottomBarWhenPushed,
                              (IMP *)&biliOriginalSetHidesBottomBarWhenPushed);
    biliSwizzleInstanceMethod([UITabBarController class], @selector(tabBar:didSelectItem:),
                              (IMP)biliHookTabBarDidSelectItem, (IMP *)&biliOriginalTabBarDidSelectItem);
    biliSwizzleInstanceMethod([UITabBar class], @selector(layoutSubviews),
                              (IMP)biliHookLayoutSubviews, (IMP *)&biliOriginalLayoutSubviews);
}

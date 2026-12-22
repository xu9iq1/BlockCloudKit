#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdlib.h>

static NSError *BCKDisabledError(void) {
    return [NSError errorWithDomain:@"CKErrorDomain"
                               code:9 /* CKErrorNotAuthenticated */
                           userInfo:@{NSLocalizedDescriptionKey: @"CloudKit disabled in sideloaded environment"}];
}

@interface BlockCloudKitProxy : NSObject
+ (instancetype)sharedProxy;
@end

@implementation BlockCloudKitProxy

+ (instancetype)sharedProxy {
    static BlockCloudKitProxy *proxy = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        proxy = [[self alloc] init];
    });
    return proxy;
}

- (NSString *)containerIdentifier {
    return @"iCloud.disabled.local";
}

- (id)privateCloudDatabase {
    return self;
}

- (id)publicCloudDatabase {
    return self;
}

- (id)sharedCloudDatabase {
    return self;
}

- (id)databaseWithDatabaseScope:(NSInteger)scope {
    return self;
}

- (NSInteger)databaseScope {
    return 2; /* CKDatabaseScopePrivate */
}

- (void)accountStatusWithCompletionHandler:(void (^)(NSInteger, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(3 /* CKAccountStatusNoAccount */, nil);
    });
}

- (void)fetchUserRecordIDWithCompletionHandler:(void (^)(id, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)addOperation:(id)operation {
}

- (void)saveRecord:(id)record completionHandler:(void (^)(id, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)fetchRecordWithID:(id)recordID completionHandler:(void (^)(id, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)deleteRecordWithID:(id)recordID completionHandler:(void (^)(id, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)performQuery:(id)query inZoneWithID:(id)zoneID completionHandler:(void (^)(NSArray *, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)fetchAllRecordZonesWithCompletionHandler:(void (^)(NSArray *, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (void)fetchAllSubscriptionsWithCompletionHandler:(void (^)(NSArray *, NSError *))completionHandler {
    if (!completionHandler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completionHandler(nil, BCKDisabledError());
    });
}

- (BOOL)isKindOfClass:(Class)aClass {
    if ([super isKindOfClass:aClass]) return YES;
    Class ckContainer = NSClassFromString(@"CKContainer");
    Class ckDatabase = NSClassFromString(@"CKDatabase");
    return (ckContainer && aClass == ckContainer) || (ckDatabase && aClass == ckDatabase);
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if ([super respondsToSelector:aSelector]) return YES;
    Class ckContainer = NSClassFromString(@"CKContainer");
    Class ckDatabase = NSClassFromString(@"CKDatabase");
    return (ckContainer && [ckContainer instancesRespondToSelector:aSelector]) ||
           (ckDatabase && [ckDatabase instancesRespondToSelector:aSelector]);
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
    if (sig) return sig;

    Class ckContainer = NSClassFromString(@"CKContainer");
    if (ckContainer) {
        sig = [ckContainer instanceMethodSignatureForSelector:aSelector];
        if (sig) return sig;
    }

    Class ckDatabase = NSClassFromString(@"CKDatabase");
    if (ckDatabase) {
        sig = [ckDatabase instanceMethodSignatureForSelector:aSelector];
        if (sig) return sig;
    }

    return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    NSUInteger returnLength = invocation.methodSignature.methodReturnLength;
    if (returnLength > 0) {
        void *zero = calloc(1, returnLength);
        if (zero) {
            [invocation setReturnValue:zero];
            free(zero);
        }
    }
}

@end

static id hook_defaultContainer(id self, SEL _cmd) {
    return [BlockCloudKitProxy sharedProxy];
}

static id hook_containerWithIdentifier(id self, SEL _cmd, NSString *identifier) {
    return [BlockCloudKitProxy sharedProxy];
}

__attribute__((constructor))
static void BlockCloudKitInit(void) {
    dlopen("/System/Library/Frameworks/CloudKit.framework/CloudKit", RTLD_NOW | RTLD_GLOBAL);

    Class ckClass = NSClassFromString(@"CKContainer");
    if (!ckClass) return;

    Method mDefault = class_getClassMethod(ckClass, NSSelectorFromString(@"defaultContainer"));
    if (mDefault) {
        method_setImplementation(mDefault, (IMP)hook_defaultContainer);
    }

    Method mWithID = class_getClassMethod(ckClass, NSSelectorFromString(@"containerWithIdentifier:"));
    if (mWithID) {
        method_setImplementation(mWithID, (IMP)hook_containerWithIdentifier);
    }
}

//
//  SpliceKitCloudKitOffline.m
//  Answer CloudKit for a patched Final Cut Pro that is not allowed to use it.
//
//  Re-signing Final Cut Pro drops Apple's iCloud entitlements, and macOS kills a
//  self-signed app that claims them (they need Apple's provisioning profile). In
//  a process without com.apple.developer.icloud-services, CloudKit does not throw:
//  +[CKContainer containerWithIdentifier:] hits a brk ("In order to use CloudKit,
//  your process must have a com.apple.developer.icloud-services entitlement") and
//  the app dies with SIGTRAP.
//
//  Final Cut Pro 13 starts such a call on its own at launch: PMLCloudContent's
//  CloudContentLibraryManager (the cloud content library behind FlexMusic and the
//  MotionVFX catalog) asks CloudContent for its container from a Swift task, past
//  the CloudContent feature flags SpliceKit already turns off.
//
//  So, only when the process lacks that entitlement, the container factories hand
//  back stand-ins that answer the calls CloudContent makes the way CloudKit does
//  for a Mac with no iCloud account: account status "no account", and every
//  operation finished with CKErrorNotAuthenticated. Nothing reaches iCloud, and
//  Final Cut Pro carries on without its cloud content, as patched copies always have.
//

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import "SpliceKit.h"

static NSString * const kSpliceKitCKErrorDomain = @"CKErrorDomain";
static const NSInteger kSpliceKitCKErrorNotAuthenticated = 9;   // CKErrorNotAuthenticated
static const NSInteger kSpliceKitCKAccountStatusNoAccount = 3;  // CKAccountStatusNoAccount

static Class sOfflineContainerClass = Nil;
static Class sOfflineDatabaseClass = Nil;
static NSMutableDictionary<NSString *, id> *sOfflineContainers = nil;  // kept for the process lifetime
static NSMutableDictionary<NSString *, id> *sOfflineDatabases = nil;   // "<identifier>|<scope>"
static NSLock *sOfflineLock = nil;
static BOOL sCloudKitOfflineInstalled = NO;

static const void *kIdentifierKey = &kIdentifierKey;
static const void *kScopeKey = &kScopeKey;
static const void *kContainerKey = &kContainerKey;

static NSError *SpliceKit_cloudKitOfflineError(void) {
    return [NSError errorWithDomain:kSpliceKitCKErrorDomain
                               code:kSpliceKitCKErrorNotAuthenticated
                           userInfo:@{NSLocalizedDescriptionKey:
                                          @"iCloud is not available in the SpliceKit copy of Final Cut Pro."}];
}

// YES when this process may use CloudKit (it carries icloud-services with CloudKit).
static BOOL SpliceKit_processHasCloudKitEntitlement(void) {
    SecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.developer.icloud-services"), NULL);
    CFRelease(task);
    if (!value) return NO;
    BOOL ok = NO;
    id services = (__bridge id)value;
    if ([services isKindOfClass:[NSString class]]) {
        ok = [services isEqualToString:@"*"] || [services containsString:@"CloudKit"];
    } else if ([services isKindOfClass:[NSArray class]]) {
        for (id service in services) {
            if ([service isKindOfClass:[NSString class]] &&
                ([service isEqualToString:@"CloudKit"] || [service isEqualToString:@"CloudKit-Anonymous"])) {
                ok = YES;
            }
        }
    }
    CFRelease(value);
    return ok;
}

#pragma mark - Finishing operations

static IMP sOrigCKOperationStart = NULL;

// End a CloudKit operation that would have to reach iCloud: run the completion blocks
// CloudContent and the CloudKit Swift overlay listen to (queryResultBlock and
// fetchRecordsResultBlock are built on the ObjC ones) with "not signed in to iCloud",
// then mark it finished (CKOperation's -setIsFinished:, which posts the KVO change), so
// an NSOperationQueue running it, and anything that depends on it, carries on.
// CloudKit's own -_finishOnCallbackQueueWithError: does nothing for an operation that
// never started, and cancel + -start goes through container internals the stand-in
// does not have (both checked in tests/objc/cloudkit_offline_test.m).
static void SpliceKit_finishOfflineOperation(id operation) {
    if (!operation) return;
    SpliceKit_log(@"[CloudKitOffline] Finishing %@ with 'not signed in to iCloud'", NSStringFromClass([operation class]));
    NSError *error = SpliceKit_cloudKitOfflineError();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            for (NSString *name in @[@"queryCompletionBlock", @"fetchRecordsCompletionBlock",
                                     @"modifyRecordsCompletionBlock"]) {
                SEL sel = NSSelectorFromString(name);
                if (![operation respondsToSelector:sel]) continue;
                id block = ((id (*)(id, SEL))objc_msgSend)(operation, sel);
                if (!block) continue;
                if ([name isEqualToString:@"modifyRecordsCompletionBlock"]) {
                    ((void (^)(id, id, NSError *))block)(nil, nil, error);
                } else {
                    ((void (^)(id, NSError *))block)(nil, error);
                }
            }
            if ([operation respondsToSelector:@selector(completionBlock)]) {
                void (^block)(void) = ((id (*)(id, SEL))objc_msgSend)(operation, @selector(completionBlock));
                if (block) block();
            }
            SEL setFinished = NSSelectorFromString(@"setIsFinished:");
            if ([operation respondsToSelector:setFinished]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(operation, setFinished, YES);
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[CloudKitOffline] Exception finishing %@: %@", NSStringFromClass([operation class]), e.reason);
        }
    });
}

#pragma mark - Stand-in classes

// Calls the stand-ins have no answer for: log them (so a new Final Cut Pro call
// shows up in splicekit.log) and return zero/nil. Their completion handlers are
// not run: the caller waits forever instead of crashing.
static NSMethodSignature *offline_methodSignatureForSelector(id self, SEL _cmd, SEL selector) {
    Class realClass = (Class)objc_getAssociatedObject([self class], &kIdentifierKey);
    NSMethodSignature *sig = realClass ? [realClass instanceMethodSignatureForSelector:selector] : nil;
    return sig ?: [NSMethodSignature signatureWithObjCTypes:"v@:"];
}

static void offline_forwardInvocation(id self, SEL _cmd, NSInvocation *invocation) {
    SpliceKit_log(@"[CloudKitOffline] Unhandled -[%@ %@]; returning nothing",
                  NSStringFromClass([self class]), NSStringFromSelector(invocation.selector));
    NSUInteger length = invocation.methodSignature.methodReturnLength;
    if (length > 0) {
        void *zero = calloc(1, length);
        [invocation setReturnValue:zero];
        free(zero);
    }
}

static BOOL offline_isKindOfClass(id self, SEL _cmd, Class cls) {
    Class realClass = (Class)objc_getAssociatedObject([self class], &kIdentifierKey);
    if (realClass && [realClass isSubclassOfClass:cls]) return YES;
    struct objc_super sup = { self, [NSObject class] };
    return ((BOOL (*)(struct objc_super *, SEL, Class))objc_msgSendSuper)(&sup, _cmd, cls);
}

// One stand-in database per container identifier and scope, kept for the process
// lifetime. It answers -container with a container it holds on to (CloudKit's Swift
// configuredWith(configuration:group:body:) traps on nil), so a copied container that
// is freed later never leaves it pointing at freed memory.
static id SpliceKit_offlineDatabase(id container, NSInteger scope) {
    id identifier = objc_getAssociatedObject(container, &kIdentifierKey);
    NSString *key = [NSString stringWithFormat:@"%@|%ld", identifier ?: @"(default)", (long)scope];
    [sOfflineLock lock];
    id db = sOfflineDatabases[key];
    if (!db) {
        // The container the factory handed out for this identifier, when there is one,
        // rather than a short-lived copy made by configuredWith(...).
        id canonical = sOfflineContainers[identifier ?: @"(default)"];
        if (canonical) container = canonical;
        db = [[sOfflineDatabaseClass alloc] init];
        objc_setAssociatedObject(db, &kScopeKey, @(scope), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(db, &kContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        sOfflineDatabases[key] = db;
    }
    [sOfflineLock unlock];
    return db;
}

static id offlineContainer_containerIdentifier(id self, SEL _cmd) {
    return objc_getAssociatedObject(self, &kIdentifierKey);
}
static id offlineContainer_databaseWithScope(id self, SEL _cmd, NSInteger scope) {
    return SpliceKit_offlineDatabase(self, scope);
}
static id offlineContainer_privateDB(id self, SEL _cmd) { return SpliceKit_offlineDatabase(self, 2); }
static id offlineContainer_publicDB(id self, SEL _cmd) { return SpliceKit_offlineDatabase(self, 1); }
static id offlineContainer_sharedDB(id self, SEL _cmd) { return SpliceKit_offlineDatabase(self, 3); }

static void offlineContainer_accountStatus(id self, SEL _cmd, void (^handler)(NSInteger, NSError *)) {
    if (!handler) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        handler(kSpliceKitCKAccountStatusNoAccount, nil);
    });
}
static void offlineContainer_fetchUserRecordID(id self, SEL _cmd, void (^handler)(id, NSError *)) {
    if (!handler) return;
    NSError *error = SpliceKit_cloudKitOfflineError();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ handler(nil, error); });
}
// CloudKit's Swift configuredWith(configuration:group:body:) copies a container:
// [[type(of: c) alloc] initWithImplementation:c.implementation convenienceConfiguration:]
// on the stand-in class. Hand back a stand-in for the same identifier.
static id offlineContainer_implementation(id self, SEL _cmd) {
    return self;
}
static id offlineContainer_initWithImplementation(id self, SEL _cmd, id implementation, id configuration) {
    NSString *identifier = nil;
    if (implementation && object_getClass(implementation) == sOfflineContainerClass) {
        identifier = objc_getAssociatedObject(implementation, &kIdentifierKey);
    }
    objc_setAssociatedObject(self, &kIdentifierKey, identifier, OBJC_ASSOCIATION_COPY_NONATOMIC);
    return self;
}

// -[CKDatabase addOperation:] / -[CKContainer addOperation:] run the operation; here it
// points at this stand-in and is started, which the start guard turns into a cancel.
static void offline_addOperation(id self, SEL _cmd, id operation) {
    if (!operation) return;
    SEL setDatabase = NSSelectorFromString(@"setDatabase:");
    if (object_getClass(self) == sOfflineDatabaseClass && [operation respondsToSelector:setDatabase]) {
        ((void (*)(id, SEL, id))objc_msgSend)(operation, setDatabase, self);
    }
    SpliceKit_finishOfflineOperation(operation);
}
// CloudKit finishes a cancelled operation through its container: -options, then
// -performBlock: with the work that runs the completion blocks.
static id offlineContainer_options(id self, SEL _cmd) {
    return nil;
}
static void offlineContainer_performBlock(id self, SEL _cmd, void (^block)(void)) {
    if (!block) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), block);
}

static id offlineDatabase_container(id self, SEL _cmd) {
    return objc_getAssociatedObject(self, &kContainerKey);
}
static NSInteger offlineDatabase_scope(id self, SEL _cmd) {
    return [objc_getAssociatedObject(self, &kScopeKey) integerValue];
}
static NSString *offline_description(id self, SEL _cmd) {
    id ident = objc_getAssociatedObject(self, &kIdentifierKey);
    return [NSString stringWithFormat:@"<%@ %p%@>", NSStringFromClass([self class]), self,
            ident ? [@" " stringByAppendingString:[ident description]] : @""];
}

static Class SpliceKit_makeStandInClass(const char *name, Class realClass) {
    Class cls = objc_allocateClassPair([NSObject class], name, 0);
    if (!cls) return objc_getClass(name);
    class_addMethod(cls, @selector(methodSignatureForSelector:), (IMP)offline_methodSignatureForSelector, "@@::");
    class_addMethod(cls, @selector(forwardInvocation:), (IMP)offline_forwardInvocation, "v@:@");
    class_addMethod(cls, @selector(isKindOfClass:), (IMP)offline_isKindOfClass, "B@:#");
    class_addMethod(cls, @selector(description), (IMP)offline_description, "@@:");
    class_addMethod(cls, @selector(debugDescription), (IMP)offline_description, "@@:");
    objc_registerClassPair(cls);
    // The real class, for method signatures and isKindOfClass:
    objc_setAssociatedObject(cls, &kIdentifierKey, realClass, OBJC_ASSOCIATION_ASSIGN);
    return cls;
}

static id SpliceKit_offlineContainer(NSString *identifier) {
    NSString *key = identifier ?: @"(default)";
    [sOfflineLock lock];
    id container = sOfflineContainers[key];
    BOOL created = NO;
    if (!container) {
        container = [[sOfflineContainerClass alloc] init];
        objc_setAssociatedObject(container, &kIdentifierKey, identifier, OBJC_ASSOCIATION_COPY_NONATOMIC);
        sOfflineContainers[key] = container;
        created = YES;
    }
    [sOfflineLock unlock];
    if (created) {
        SpliceKit_log(@"[CloudKitOffline] Final Cut Pro asked for iCloud container %@; answering offline", key);
    }
    return container;
}

#pragma mark - Factory replacements

static id offline_containerWithIdentifier(id self, SEL _cmd, NSString *identifier) {
    return SpliceKit_offlineContainer(identifier);
}
static id offline_defaultContainer(id self, SEL _cmd) {
    return SpliceKit_offlineContainer(nil);
}
static id offline_containerWithIdentifierEnvironment(id self, SEL _cmd, NSString *identifier, NSInteger environment) {
    return SpliceKit_offlineContainer(identifier);
}

// A real CKDatabaseOperation can still be started outside our database (on an
// NSOperationQueue, with configuration.container set to a stand-in). Cancel those
// instead of letting CloudKit run them against a stand-in.
static void offline_CKOperation_start(id self, SEL _cmd) {
    id container = nil;
    id database = nil;
    @try {
        if ([self respondsToSelector:@selector(configuration)]) {
            id config = ((id (*)(id, SEL))objc_msgSend)(self, @selector(configuration));
            if ([config respondsToSelector:NSSelectorFromString(@"container")])
                container = ((id (*)(id, SEL))objc_msgSend)(config, NSSelectorFromString(@"container"));
        }
        if ([self respondsToSelector:NSSelectorFromString(@"database")])
            database = ((id (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"database"));
    } @catch (NSException *e) {}

    BOOL offline = (container && object_getClass(container) == sOfflineContainerClass) ||
                   (database && object_getClass(database) == sOfflineDatabaseClass);
    if (offline) {
        SpliceKit_finishOfflineOperation(self);
        return;
    }
    ((void (*)(id, SEL))sOrigCKOperationStart)(self, _cmd);
}

// CloudKit loaded after the constructor and launch (a plug-in, a lazily opened
// framework): install when its image arrives. dyld calls this for every image, with its
// lock held, so only the cheap name check runs here.
void SpliceKit_installCloudKitOffline(const char *phase);

static void SpliceKit_cloudKitImageAdded(const struct mach_header *header, intptr_t slide) {
    if (sCloudKitOfflineInstalled) return;
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname || !strstr(info.dli_fname, "/CloudKit.framework/")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ SpliceKit_installCloudKitOffline("cloudkit-loaded"); });
}

void SpliceKit_installCloudKitOffline(const char *phase) {
    if (sCloudKitOfflineInstalled) return;

    Class ckContainer = objc_getClass("CKContainer");
    Class ckDatabase = objc_getClass("CKDatabase");
    if (!ckContainer || !ckDatabase) {
        static BOOL watching = NO;
        if (!watching) {
            watching = YES;
            _dyld_register_func_for_add_image(SpliceKit_cloudKitImageAdded);
        }
        SpliceKit_log(@"[CloudKitOffline] [%s] CloudKit not loaded yet; installing when it loads", phase);
        return;
    }
    if (SpliceKit_processHasCloudKitEntitlement()) {
        SpliceKit_log(@"[CloudKitOffline] [%s] This copy may use CloudKit; left alone", phase);
        sCloudKitOfflineInstalled = YES;
        return;
    }

    sOfflineLock = [[NSLock alloc] init];
    sOfflineContainers = [NSMutableDictionary dictionary];
    sOfflineDatabases = [NSMutableDictionary dictionary];

    sOfflineContainerClass = SpliceKit_makeStandInClass("SpliceKitOfflineCKContainer", ckContainer);
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"containerIdentifier"), (IMP)offlineContainer_containerIdentifier, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"databaseWithDatabaseScope:"), (IMP)offlineContainer_databaseWithScope, "@@:q");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"privateCloudDatabase"), (IMP)offlineContainer_privateDB, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"publicCloudDatabase"), (IMP)offlineContainer_publicDB, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"sharedCloudDatabase"), (IMP)offlineContainer_sharedDB, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"accountStatusWithCompletionHandler:"), (IMP)offlineContainer_accountStatus, "v@:@?");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"fetchUserRecordIDWithCompletionHandler:"), (IMP)offlineContainer_fetchUserRecordID, "v@:@?");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"addOperation:"), (IMP)offline_addOperation, "v@:@");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"implementation"), (IMP)offlineContainer_implementation, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"options"), (IMP)offlineContainer_options, "@@:");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"performBlock:"), (IMP)offlineContainer_performBlock, "v@:@?");
    class_addMethod(sOfflineContainerClass, NSSelectorFromString(@"initWithImplementation:convenienceConfiguration:"),
                    (IMP)offlineContainer_initWithImplementation, "@@:@@");

    sOfflineDatabaseClass = SpliceKit_makeStandInClass("SpliceKitOfflineCKDatabase", ckDatabase);
    class_addMethod(sOfflineDatabaseClass, NSSelectorFromString(@"addOperation:"), (IMP)offline_addOperation, "v@:@");
    class_addMethod(sOfflineDatabaseClass, NSSelectorFromString(@"databaseScope"), (IMP)offlineDatabase_scope, "q@:");
    class_addMethod(sOfflineDatabaseClass, NSSelectorFromString(@"container"), (IMP)offlineDatabase_container, "@@:");

    Class meta = object_getClass(ckContainer);
    struct { const char *sel; IMP imp; } factories[] = {
        { "containerWithIdentifier:", (IMP)offline_containerWithIdentifier },
        { "defaultContainer", (IMP)offline_defaultContainer },
        { "containerWithIdentifier:environment:", (IMP)offline_containerWithIdentifierEnvironment },
    };
    int replaced = 0;
    for (size_t i = 0; i < sizeof(factories) / sizeof(factories[0]); i++) {
        Method m = class_getInstanceMethod(meta, sel_registerName(factories[i].sel));
        if (m) {
            method_setImplementation(m, factories[i].imp);
            replaced++;
        }
    }

    Class ckOperation = objc_getClass("CKOperation");
    Method start = ckOperation ? class_getInstanceMethod(ckOperation, @selector(start)) : NULL;
    if (start) sOrigCKOperationStart = method_setImplementation(start, (IMP)offline_CKOperation_start);

    sCloudKitOfflineInstalled = YES;
    SpliceKit_log(@"[CloudKitOffline] [%s] No iCloud entitlement: %d CKContainer factories answer offline%@",
                  phase, replaced, start ? @", CKOperation start guarded" : @"");
}

//
//  cloudkit_offline_test.m
//  Offline checks for Sources/Core/SpliceKitCloudKitOffline.m, built and run by
//  tests/test_cloudkit_offline.py (no Final Cut Pro needed).
//
//  This program is signed ad hoc with no iCloud entitlement, like the patched Final
//  Cut Pro. Without the stand-ins, +[CKContainer containerWithIdentifier:] would kill
//  it with SIGTRAP. With them installed, it checks that the calls Final Cut Pro 13's
//  CloudContent makes are answered the way CloudKit answers a Mac with no iCloud
//  account, and that operations finish with an error instead of hanging or crashing.
//
//  cloudkit_offline_test check    run the assertions; print "ok", exit 1 on any failure
//

#import <Foundation/Foundation.h>
#import <CloudKit/CloudKit.h>
#import <objc/message.h>

void SpliceKit_installCloudKitOffline(const char *phase);

void SpliceKit_log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    fprintf(stderr, "%s\n", line.UTF8String);
}

static int sFailures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL: "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); sFailures++; } } while (0)

static BOOL waitFor(dispatch_semaphore_t sem) {
    return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2 || strcmp(argv[1], "check") != 0) {
            fprintf(stderr, "usage: cloudkit_offline_test check\n");
            return 2;
        }
        SpliceKit_installCloudKitOffline("test");

        // Final Cut Pro 13's CloudContent asks for this container at launch.
        CKContainer *container = [CKContainer containerWithIdentifier:@"com.apple.videoapps.cloudcontent.finalcutapp"];
        CHECK(container != nil, "containerWithIdentifier: returned nil");
        CHECK([container isKindOfClass:[CKContainer class]], "stand-in container is not a CKContainer");
        CHECK([container.containerIdentifier isEqualToString:@"com.apple.videoapps.cloudcontent.finalcutapp"],
              "containerIdentifier is %s", container.containerIdentifier.UTF8String);
        CHECK([CKContainer containerWithIdentifier:@"com.apple.videoapps.cloudcontent.finalcutapp"] == container,
              "the same identifier did not give the same container");
        CHECK([CKContainer defaultContainer] != nil, "defaultContainer returned nil");

        // CloudKit's Swift configuredWith(...) copies the container through these.
        id impl = ((id (*)(id, SEL))objc_msgSend)(container, NSSelectorFromString(@"implementation"));
        id copy = ((id (*)(id, SEL, id, id))objc_msgSend)([[container class] alloc],
            NSSelectorFromString(@"initWithImplementation:convenienceConfiguration:"), impl, nil);
        CHECK([copy isKindOfClass:[CKContainer class]], "configured copy is not a CKContainer");
        CHECK([((CKContainer *)copy).containerIdentifier isEqualToString:container.containerIdentifier],
              "configured copy lost the container identifier");
        // A database asked for through a copy must stay valid once the copy is freed.
        __weak id weakCopy = copy;
        CKDatabase *copyDB = nil;
        @autoreleasepool {
            copyDB = [(CKContainer *)copy databaseWithDatabaseScope:CKDatabaseScopePublic];
            copy = nil;
        }
        id copyDBContainer = ((id (*)(id, SEL))objc_msgSend)(copyDB, NSSelectorFromString(@"container"));
        CHECK(copyDBContainer != nil && [((CKContainer *)copyDBContainer).containerIdentifier
                  isEqualToString:container.containerIdentifier],
              "database lost its container after the copy that asked for it was freed");
        (void)weakCopy;

        CKDatabase *db = [container databaseWithDatabaseScope:CKDatabaseScopePublic];
        CHECK(db != nil, "databaseWithDatabaseScope: returned nil");
        CHECK([db isKindOfClass:[CKDatabase class]], "stand-in database is not a CKDatabase");
        // CloudKit's Swift configuredWith(configuration:group:body:) traps when this is nil.
        id dbContainer = ((id (*)(id, SEL))objc_msgSend)(db, NSSelectorFromString(@"container"));  // private
        CHECK(dbContainer == container, "database.container is not its container");
        CHECK(db.databaseScope == CKDatabaseScopePublic, "databaseScope is %ld", (long)db.databaseScope);
        CHECK(container.publicCloudDatabase == db, "publicCloudDatabase is another object");
        CHECK(container.privateCloudDatabase.databaseScope == CKDatabaseScopePrivate, "privateCloudDatabase scope");

        __block CKAccountStatus status = -1;
        dispatch_semaphore_t accountDone = dispatch_semaphore_create(0);
        [container accountStatusWithCompletionHandler:^(CKAccountStatus s, NSError *error) {
            status = s;
            dispatch_semaphore_signal(accountDone);
        }];
        CHECK(waitFor(accountDone), "accountStatus handler never ran");
        CHECK(status == CKAccountStatusNoAccount, "account status %ld, expected no account", (long)status);

        __block NSError *userError = nil;
        dispatch_semaphore_t userDone = dispatch_semaphore_create(0);
        [container fetchUserRecordIDWithCompletionHandler:^(CKRecordID *recordID, NSError *error) {
            userError = error;
            dispatch_semaphore_signal(userDone);
        }];
        CHECK(waitFor(userDone), "fetchUserRecordID handler never ran");
        CHECK(userError.code == CKErrorNotAuthenticated, "fetchUserRecordID error %ld", (long)userError.code);

        // A query added to the database finishes with "not authenticated".
        CKQueryOperation *query = [[CKQueryOperation alloc] initWithQuery:
            [[CKQuery alloc] initWithRecordType:@"Asset" predicate:[NSPredicate predicateWithValue:YES]]];
        __block NSError *queryError = nil;
        dispatch_semaphore_t queryDone = dispatch_semaphore_create(0);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        query.queryCompletionBlock = ^(CKQueryCursor *cursor, NSError *error) {
            queryError = error;
            dispatch_semaphore_signal(queryDone);
        };
#pragma clang diagnostic pop
        [db addOperation:query];
        CHECK(waitFor(queryDone), "query completion never ran");
        CHECK([queryError.domain isEqualToString:CKErrorDomain] && queryError.code == CKErrorNotAuthenticated,
              "query error %s %ld", queryError.domain.UTF8String, (long)queryError.code);
        for (int i = 0; i < 100 && !query.isFinished; i++) usleep(20000);
        CHECK(query.isFinished, "query never reported finished");

        // An operation run on an ordinary queue against the stand-in container is finished
        // by the CKOperation start guard instead of reaching CloudKit.
        CKFetchRecordsOperation *fetch = [[CKFetchRecordsOperation alloc] initWithRecordIDs:
            @[[[CKRecordID alloc] initWithRecordName:@"one"]]];
        fetch.database = db;
        __block NSError *fetchError = nil;
        dispatch_semaphore_t fetchDone = dispatch_semaphore_create(0);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        fetch.fetchRecordsCompletionBlock = ^(NSDictionary *records, NSError *error) {
            fetchError = error;
            dispatch_semaphore_signal(fetchDone);
        };
#pragma clang diagnostic pop
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 1;   // a serial queue stalls if an operation never finishes
        NSBlockOperation *after = [NSBlockOperation blockOperationWithBlock:^{}];
        [after addDependency:fetch];
        [queue addOperation:fetch];
        [queue addOperation:after];
        CHECK(waitFor(fetchDone), "fetch completion never ran");
        CHECK(fetchError.code == CKErrorNotAuthenticated, "fetch error %ld", (long)fetchError.code);
        for (int i = 0; i < 100 && !after.isFinished; i++) usleep(20000);
        CHECK(fetch.isFinished, "fetch never reported finished");
        CHECK(after.isFinished, "the operation queued after the fetch never ran");
    }
    if (sFailures) return 1;
    printf("ok\n");
    return 0;
}

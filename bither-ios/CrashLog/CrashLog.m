//
//  CrashLog.m
//  bither-ios
//
//  Copyright 2014 http://Bither.net
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.

#import "CrashLog.h"
#import <KSCrash/KSCrashAdvanced.h>

// KSCrash 0.0.9 reads past EOF when a crash interrupts a JSON write.
// It also uses the same decoder for the launch statistics file during install.
@interface BitherCrashReportStore : KSCrashReportStore
@end

@implementation BitherCrashReportStore

- (NSDictionary *)dictionaryAtPath:(NSString *)path maxBytes:(NSUInteger)limit {
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (![attributes.fileType isEqual:NSFileTypeRegular] || !attributes.fileSize || attributes.fileSize > limit) return nil;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || data.length > limit) return nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

- (BOOL)prepareCrashState {
    NSString *bundle = NSBundle.mainBundle.infoDictionary[@"CFBundleName"];
    if (!bundle.length) return NO;
    NSString *path = [self.path stringByAppendingPathComponent:[bundle stringByAppendingString:@"-CrashState.json"]];
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files fileExistsAtPath:path]) return YES;
    // KSCrash 0.0.9 writes a flat, numeric dictionary of about 200 bytes.
    NSDictionary *state = [self dictionaryAtPath:path maxBytes:4096];
    BOOL valid = [state[@"version"] isEqual:@1];
    for (id value in state.allValues) {
        if (![value isKindOfClass:NSNumber.class]) valid = NO;
    }
    if (valid) return YES;
    // Reset only the reporter's invalid statistics. If unavailable, skip installation.
    NSDictionary *attributes = [files attributesOfItemAtPath:path error:nil];
    return [attributes.fileType isEqual:NSFileTypeRegular] && [files removeItemAtPath:path error:nil];
}

- (BOOL)isCompleteReportAtPath:(NSString *)path {
    @autoreleasepool {
        NSDictionary *report = [self dictionaryAtPath:path maxBytes:4 * 1024 * 1024];
        NSDictionary *crash = report[@"crash"];
        if (![report[@"report"] isKindOfClass:NSDictionary.class] || ![crash isKindOfClass:NSDictionary.class]) return NO;
        if (crash[@"crashed_thread"]) return [crash[@"crashed_thread"] isKindOfClass:NSDictionary.class];
        if (![crash[@"threads"] isKindOfClass:NSArray.class]) return NO;
        for (id thread in crash[@"threads"]) {
            if (![thread isKindOfClass:NSDictionary.class]) return NO;
        }
        return YES;
    }
}

- (NSDictionary *)reportWithID:(NSString *)reportID {
    if (![self isCompleteReportAtPath:[self pathToCrashReportWithID:reportID]]) return nil;
    NSString *secondary = [self pathToRecrashReportWithID:reportID];
    if ([[NSFileManager defaultManager] fileExistsAtPath:secondary] &&
        ![self isCompleteReportAtPath:secondary]) return nil;
    @try {
        return [super reportWithID:reportID];
    } @catch (NSException *exception) {
        // A structurally invalid report can also fail during KSCrash's symbolication.
        return nil;
    }
}

- (void)processPendingReports:(dispatch_block_t)process {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *marker = [self.path stringByAppendingPathComponent:@".processing-reports"];
    if ([files fileExistsAtPath:marker]) {
        // Last launch ended inside the decoder or formatter. Never retry that batch.
        // As with KSCrash's KSCDeleteAlways, this affects crash reports only.
        [self deleteAllReports];
        [files removeItemAtPath:marker error:nil];
        return;
    }
    if (!self.reportCount || ![NSData.data writeToFile:marker options:NSDataWritingWithoutOverwriting error:nil]) return;
    @try {
        process();
    } @catch (NSException *exception) {
        // Keep the marker so the next launch can skip the failed batch.
        return;
    }
    [files removeItemAtPath:marker error:nil];
}

@end

@implementation CrashLog

+ (void)initCrashLog {
    // Leave fatal signals to ASan in instrumented builds.
#if !__has_feature(address_sanitizer)
    KSCrash *handler = [KSCrash sharedInstance];
    if (!handler.crashReportStore.path.length) return;
    BitherCrashReportStore *store = [[BitherCrashReportStore alloc] initWithPath:handler.crashReportStore.path];
    if (![store prepareCrashState]) return;
    handler.crashReportStore = store;
    handler.introspectMemory = NO;
    GCCrashInstallation *installation = (GCCrashInstallation *) [GCCrashInstallation sharedInstance];
    [installation install];
#if DEBUG
    // Debug builds keep diagnostics local but still bound the cache.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [store pruneReportsLeaving:5];
    });
#else
    // Only decode previous reports after the wallet has reached the foreground.
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __block id observer = nil;
    observer = [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                   queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        observer = nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [store processPendingReports:^{
                [installation sendAllReportsWithCompletion:nil];
            }];
        });
    }];
#endif
#endif
}

@end

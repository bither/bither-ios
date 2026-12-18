//
//  bither_iosTests.m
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

#import <XCTest/XCTest.h>
#import "AppDelegate.h"

#import <KSCrash/KSCrashReportStore.h>

@interface KSCrashReportStore (CrashRecoveryTests)
- (BOOL)prepareCrashState;
- (void)processPendingReports:(dispatch_block_t)process;
@end

@interface bither_iosTests : XCTestCase

@end

@implementation bither_iosTests

- (void)setUp
{
    [super setUp];
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown
{
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [super tearDown];
}

- (void)withCrashStore:(void (^)(KSCrashReportStore *store))test {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *files = NSFileManager.defaultManager;
    XCTAssertTrue([files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]);
    @try {
        KSCrashReportStore *store = [[NSClassFromString(@"BitherCrashReportStore") alloc] initWithPath:path];
        XCTAssertNotNil(store);
        test(store);
    } @finally {
        [files removeItemAtPath:path error:nil];
    }
}

- (void)testCrashStateRecoveryPreservesValidStatistics {
    [self withCrashStore:^(KSCrashReportStore *store) {
        NSString *name = [NSBundle.mainBundle.infoDictionary[@"CFBundleName"] stringByAppendingString:@"-CrashState.json"];
        NSString *path = [store.path stringByAppendingPathComponent:name];
        XCTAssertTrue([store prepareCrashState]);
        for (NSString *invalid in @[@"", @"{\"version\":1", @"[]", @"{\"version\":1,\"invalid\":[0]}"]) {
            XCTAssertTrue([invalid writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            XCTAssertTrue([store prepareCrashState]);
            XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:path]);
        }
        NSData *state = [@"{\"version\":1,\"crashedLastLaunch\":true}" dataUsingEncoding:NSUTF8StringEncoding];
        XCTAssertTrue([state writeToFile:path atomically:YES]);
        XCTAssertTrue([store prepareCrashState]);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], state);
    }];
}

- (void)testInterruptedReportProcessingIsNotRetriedOnRelaunch {
    [self withCrashStore:^(KSCrashReportStore *store) {
        NSString *other = [store.path stringByAppendingPathComponent:@"unrelated"];
        XCTAssertTrue([NSData.data writeToFile:other atomically:YES]);
        XCTAssertTrue([NSData.data writeToFile:[store pathToCrashReportWithID:@"failed"] atomically:YES]);
        __block NSUInteger attempts = 0;
        [store processPendingReports:^{
            attempts++;
            [NSException raise:NSInvalidArgumentException format:@"simulated formatter failure"];
        }];
        KSCrashReportStore *reopened = [[store.class alloc] initWithPath:store.path];
        [reopened processPendingReports:^{ attempts++; }];
        XCTAssertEqual(attempts, 1u);
        XCTAssertEqual(reopened.reportCount, 0u);
        XCTAssertTrue([NSFileManager.defaultManager fileExistsAtPath:other]);
        XCTAssertTrue([NSData.data writeToFile:[reopened pathToCrashReportWithID:@"new"] atomically:YES]);
        [reopened processPendingReports:^{ attempts++; }];
        XCTAssertEqual(attempts, 2u);
    }];
}

- (void)testTruncatedCrashReportsDoNotPreventLoadingCompleteReports {
    [self withCrashStore:^(KSCrashReportStore *store) {
        NSData *partial = [@"{\"crash\":{\"threads\":[{\"type\":\"objc_object\"" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *valid = [NSJSONSerialization dataWithJSONObject:@{@"report":@{@"timestamp":@1},
                                                                  @"crash":@{@"threads":@[]}}
                                                       options:0 error:nil];
        XCTAssertTrue([partial writeToFile:[store pathToCrashReportWithID:@"partial"] atomically:YES]);
        XCTAssertTrue([valid writeToFile:[store pathToCrashReportWithID:@"secondary"] atomically:YES]);
        XCTAssertTrue([partial writeToFile:[store pathToRecrashReportWithID:@"secondary"] atomically:YES]);
        XCTAssertTrue([valid writeToFile:[store pathToCrashReportWithID:@"good"] atomically:YES]);
        XCTAssertNil([store reportWithID:@"partial"]);
        XCTAssertNil([store reportWithID:@"secondary"]);
        NSData *invalid = [@"{\"report\":{},\"crash\":{\"threads\":[5]}}" dataUsingEncoding:NSUTF8StringEncoding];
        XCTAssertTrue([invalid writeToFile:[store pathToCrashReportWithID:@"wrongType"] atomically:YES]);
        NSData *large = [NSMutableData dataWithLength:4 * 1024 * 1024 + 1];
        XCTAssertTrue([large writeToFile:[store pathToCrashReportWithID:@"oversized"] atomically:YES]);
        XCTAssertEqual(store.allReports.count, 1u);
        XCTAssertNotNil([store reportWithID:@"good"]);
    }];
}

- (void)testWalletWindowsBelongToTheConnectedScene
{
    UIWindow *wallet = ApplicationDelegate.window;
    UIWindowScene *scene = wallet.windowScene;
    XCTAssertNotNil(wallet.rootViewController);
    XCTAssertTrue([UIApplication.sharedApplication.connectedScenes containsObject:scene]);
    XCTAssertEqual(((id<UIWindowSceneDelegate>)scene.delegate).window, wallet);
    XCTAssertEqual([AppDelegate notificationWindow].windowScene, scene);
}

@end

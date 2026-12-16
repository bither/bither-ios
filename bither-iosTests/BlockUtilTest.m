//
//  BlockUtilTest.m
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
#import <objc/runtime.h>
#import <dlfcn.h>
#import "BlockUtil.h"
#import "BitherApi.h"
#import "PeerUtil.h"
#import "TransactionsUtil.h"
#import "AppDelegate.h"
#import "HotViewController.h"
#import "BTAddressManager.h"
#import "BTBlockChain.h"
#import "BTBlockProvider.h"
#import "BTPeerManager.h"
#import "BTDatabaseManager.h"
#import "UserDefaultsUtil.h"

// The app and its hosted test bundle both link the static pod. Exercise the same singletons as BlockUtil.
static Class walletClass(Class cls) {
    NSString *symbol = [@"OBJC_CLASS_$_" stringByAppendingString:NSStringFromClass(cls)];
    return (__bridge Class)dlsym(RTLD_MAIN_ONLY, symbol.UTF8String) ?: cls;
}

@interface BlockUtil (SPVTests)
- (void)finishDownloadingBlock:(BTBlock *)block;
- (void)checkInitialHeight:(NSNotification *)notification;
@end

@interface BitherApi (SPVTests)
- (void)getSPVJSON:(NSString *)url completion:(void (^)(id json))completion;
@end

@interface PeerRestartRecorder : NSObject
@property(strong) NSMutableArray *events;
@property BOOL running;
@property BOOL connected;
@property BOOL doneSyncFromSPV;
@property BOOL syncSpvFinish;
@property BOOL allSyncComplete;
@property NetworkStatus currentReachabilityStatus;
@property(strong) BTBlock *confirmed;
@property(strong) BTBlock *pendingHeightCheck;
@property(copy) void (^verify)(BOOL);
@end

@implementation PeerRestartRecorder
- (void)confirmInitialBlock:(BTBlock *)block forHeightCheck:(BTBlock *)candidate {
    if (candidate == self.pendingHeightCheck) self.confirmed = block;
}
- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint completion:(void (^)(BOOL))completion {
    self.verify = completion;
}
- (void)clearPeers { [self.events addObject:@"clear"]; }
- (void)start { self.running = YES; [self.events addObject:@"start"]; }
- (void)stop { self.running = self.connected = NO; [self.events addObject:@"stop"]; }
- (void)continuePeerStartup { [self.events addObject:@"resume"]; }
@end

@interface AppDelegate (NetworkTests)
- (void)stopPeerWithFetch;
@end

@interface HotViewController (NetworkTests)
- (void)showAlert:(NSString *)alert;
- (void)reachabilityChange:(NSNotification *)note;
@end

// Exercise the banner without loading the wallet tabs or starting their network requests.
@interface TestHotViewController : HotViewController
@end

@implementation TestHotViewController
- (void)loadView { self.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 640)]; }
- (void)viewDidLoad {}
@end

@interface BlockUtilTest : XCTestCase <DowloadSpvDelegate>
@property NSUInteger successes;
@property NSUInteger failures;
@property(copy) NSArray *responses;
@property(strong) NSMutableArray *requests;
@end

@implementation BlockUtilTest

- (void)success { self.successes++; }
- (void)error { self.failures++; }

- (void)withHotPeers:(void (^)(PeerUtil *, PeerRestartRecorder *))test {
    PeerRestartRecorder *recorder = [PeerRestartRecorder new];
    recorder.events = [NSMutableArray array];
    recorder.running = recorder.connected = YES;
    recorder.syncSpvFinish = recorder.doneSyncFromSPV = recorder.allSyncComplete = YES;
    Method peer = class_getClassMethod(walletClass(BTPeerManager.class), @selector(instance));
    Method blocks = class_getClassMethod(BlockUtil.class, @selector(instance));
    Method addresses = class_getClassMethod(walletClass(BTAddressManager.class), @selector(instance));
    IMP stub = imp_implementationWithBlock(^id(id receiver) { return recorder; });
    IMP oldPeer = method_setImplementation(peer, stub);
    IMP oldBlocks = method_setImplementation(blocks, stub);
    IMP oldAddresses = method_setImplementation(addresses, stub);
    UserDefaultsUtil *defaults = [UserDefaultsUtil instance];
    BOOL wifi = defaults.getSyncBlockOnlyWifi;
    AppMode mode = [BTSettings instance].getAppMode;
    @try {
        [[BTSettings instance] setAppMode:HOT];
        [defaults setSyncBlockOnlyWifi:YES];
        test([PeerUtil new], recorder);
    } @finally {
        method_setImplementation(peer, oldPeer);
        method_setImplementation(blocks, oldBlocks);
        method_setImplementation(addresses, oldAddresses);
        imp_removeBlock(stub);
        [defaults setSyncBlockOnlyWifi:wifi];
        [[BTSettings instance] setAppMode:mode];
        if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
    }
}

- (void)testHotWalletNetworkRecoveryRespectsWifiAndExplicitStop {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertEqual(recorder.events.count, 0u);
        [peers networkChanged:NotReachable];
        XCTAssertFalse(recorder.running);
        [peers networkChanged:ReachableViaWWAN];
        XCTAssertFalse(recorder.running);
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertTrue(recorder.running);
        [peers networkChanged:NotReachable];
        [peers stopPeer];
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertFalse(recorder.running);
        [[UserDefaultsUtil instance] setSyncBlockOnlyWifi:NO];
        recorder.running = YES;
        [peers networkChanged:NotReachable];
        [[BTSettings instance] setAppMode:COLD];
        [peers networkChanged:ReachableViaWWAN];
        XCTAssertFalse(recorder.running);
        [[BTSettings instance] setAppMode:HOT];
        [peers networkChanged:ReachableViaWWAN];
        XCTAssertTrue(recorder.running);
    }];
}

- (void)testActiveWalletResetResumesTransactionSyncOnAllowedNetwork {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        Method network = class_getClassMethod(walletClass(Reachability.class), @selector(reachabilityForInternetConnection));
        Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
        __block XCTestExpectation *resumed;
        IMP reachability = imp_implementationWithBlock(^id(id receiver) { return recorder; });
        IMP wallet = imp_implementationWithBlock(^(id receiver, VoidBlock done, ErrorHandler error, StringBlock loading) {
            [recorder.events addObject:@"sync"];
            recorder.allSyncComplete = YES;
            done();
            [resumed fulfill];
        });
        IMP oldNetwork = method_setImplementation(network, reachability);
        IMP oldSync = method_setImplementation(sync, wallet);
        @try {
            for (NSNumber *status in @[@(ReachableViaWiFi), @(ReachableViaWWAN)]) {
                recorder.connected = recorder.running = recorder.allSyncComplete = NO;
                [recorder.events removeAllObjects];
                recorder.currentReachabilityStatus = status.intValue;
                resumed = [self expectationWithDescription:@"Wallet sync finishes before peer startup"];
                [peers clearPeerAndRestart];
                if (status.intValue == ReachableViaWWAN) {
                    XCTAssertFalse(recorder.running);
                    XCTAssertFalse([recorder.events containsObject:@"sync"]);
                    recorder.currentReachabilityStatus = ReachableViaWiFi;
                    [peers networkChanged:ReachableViaWiFi];
                }
                [self waitForExpectationsWithTimeout:2 handler:nil];
                XCTAssertTrue(recorder.running);
                XCTAssertEqualObjects(recorder.events.firstObject, @"clear");
                XCTAssertLessThan([recorder.events indexOfObject:@"sync"], [recorder.events indexOfObject:@"start"]);
            }
        } @finally {
            method_setImplementation(network, oldNetwork);
            method_setImplementation(sync, oldSync);
            imp_removeBlock(reachability);
            imp_removeBlock(wallet);
        }
    }];
}

- (void)testInitialHeadersWaitForWifiBeforeWalletSync {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.doneSyncFromSPV = recorder.allSyncComplete = NO;
        [peers networkChanged:ReachableViaWWAN];
        XCTAssertFalse(recorder.running);
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertTrue(recorder.running);
        [peers networkChanged:NotReachable];
        [peers stopPeer];
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testBackgroundFetchStopsPendingRetriesAndNetworkResumeOnlyInBackground {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        UIApplication *app = UIApplication.sharedApplication;
        AppDelegate *delegate = (AppDelegate *)app.delegate;
        __block UIApplicationState state = UIApplicationStateActive;
        Method appState = class_getInstanceMethod(app.class, @selector(applicationState));
        Method util = class_getClassMethod(PeerUtil.class, @selector(instance));
        IMP getState = imp_implementationWithBlock(^UIApplicationState(id receiver) { return state; });
        IMP getUtil = imp_implementationWithBlock(^id(id receiver) { return peers; });
        IMP oldState = method_setImplementation(appState, getState);
        IMP oldUtil = method_setImplementation(util, getUtil);
        @try {
            recorder.connected = NO;
            [delegate stopPeerWithFetch];
            XCTAssertTrue(recorder.running);
            state = UIApplicationStateBackground;
            [peers networkChanged:NotReachable];
            [delegate stopPeerWithFetch];
            [peers networkChanged:ReachableViaWiFi];
            XCTAssertFalse(recorder.running);
            recorder.running = YES;
            [delegate stopPeerWithFetch];
            XCTAssertFalse(recorder.running);
        } @finally {
            method_setImplementation(util, oldUtil);
            method_setImplementation(appState, oldState);
            imp_removeBlock(getUtil);
            imp_removeBlock(getState);
        }
    }];
}

- (void)testOfflineBannerClearsOnRestoreAndPreservesSyncText {
    TestHotViewController *controller = [TestHotViewController new];
    UILabel *label = [UILabel new];
    [controller.view addSubview:label];
    [controller setValue:label forKey:@"lblAlert"];
    PeerRestartRecorder *network = [PeerRestartRecorder new];
    [controller setValue:network forKey:@"reachability"];
    @try {
        network.currentReachabilityStatus = NotReachable;
        [controller showAlert:nil];
        XCTAssertEqualObjects(label.text, NSLocalizedString(@"tip_network_error", nil));
        XCTAssertFalse(label.hidden);
        network.currentReachabilityStatus = ReachableViaWWAN;
        [controller reachabilityChange:nil];
        XCTAssertTrue(label.hidden);
        network.currentReachabilityStatus = NotReachable;
        [controller showAlert:@"syncing"];
        network.currentReachabilityStatus = ReachableViaWiFi;
        [controller reachabilityChange:nil];
        XCTAssertEqualObjects(label.text, @"syncing");
        XCTAssertFalse(label.hidden);
    } @finally {
        [controller setValue:nil forKey:@"reachability"];
    }
}

- (void)withWalletDatabase:(void (^)(FMDatabaseQueue *, UserDefaultsUtil *))test {
    BTDatabaseManager *manager = [walletClass(BTDatabaseManager.class) instance];
    FMDatabaseQueue *queue = [FMDatabaseQueue databaseQueueWithPath:@":memory:"];
    [queue inDatabase:^(FMDatabase *db) {
        XCTAssertTrue([db executeUpdate:[manager valueForKey:@"blocksSql"]]);
        XCTAssertTrue([db executeUpdate:[manager valueForKey:@"txsSql"]]);
    }];

    // Use the real chain and provider against an isolated database on this test thread.
    NSThread *testThread = NSThread.currentThread;
    Method method = class_getInstanceMethod(manager.class, @selector(getTxDbQueue));
    IMP original = method_getImplementation(method);
    IMP isolated = imp_implementationWithBlock(^FMDatabaseQueue *(id receiver) {
        if (NSThread.currentThread == testThread) return queue;
        return ((FMDatabaseQueue *(*)(id, SEL))original)(receiver, @selector(getTxDbQueue));
    });
    UserDefaultsUtil *defaults = [UserDefaultsUtil instance];
    BOOL previousFlag = defaults.getDownloadSpvFinish;
    NSString *key = @"bitheri.mainnet.spvCheckpoint.v1";
    NSData *previousCheckpoint = [NSUserDefaults.standardUserDefaults dataForKey:key];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    self.requests = [NSMutableArray array];
    Method request = class_getInstanceMethod(BitherApi.class, @selector(getSPVJSON:completion:));
    IMP stub = imp_implementationWithBlock(^(id receiver, NSString *url, void (^reply)(id)) {
        NSUInteger index = self.requests.count;
        [self.requests addObject:url];
        id response = index < self.responses.count ? self.responses[index] : nil;
        reply(response == NSNull.null ? nil : response);
    });
    IMP originalRequest = method_setImplementation(request, stub);
    method_setImplementation(method, isolated);
    @try {
        test(queue, defaults);
    } @finally {
        method_setImplementation(request, originalRequest);
        imp_removeBlock(stub);
        [NSUserDefaults.standardUserDefaults setObject:previousCheckpoint forKey:key];
        method_setImplementation(method, original);
        imp_removeBlock(isolated);
        [defaults setDownloadSpvFinish:previousFlag];
        [queue close];
    }
}

- (NSDictionary *)mempoolBlock:(BTBlock *)block {
    return @{@"id": [NSString hexWithData:block.blockHash.reverse], @"height": @(block.blockNo),
             @"version": @(block.blockVer), @"previousblockhash": [NSString hexWithData:block.blockPrev.reverse],
             @"merkle_root": [NSString hexWithData:block.blockRoot.reverse], @"timestamp": @(block.blockTime),
             @"bits": @(block.blockBits), @"nonce": @(block.blockNonce)};
}

- (BTBlock *)sampleBoundary {
    BTBlock *block = [BTBlock blockWithMessage:(@"00e0a628f35c793db65a724843b054e894fe3aca2b233df807b901000000000000000000"
                                               @"07c800182295e6278f4f7478317b213d1b542c2dde120eafe214855d495c94add8f41c6b09170217400abc28").hexToData];
    block.blockNo = 979776;
    return block;
}

- (BTBlock *)earlierBoundary {
    BTBlock *block = [BTBlock blockWithMessage:(@"0040bf31bfddb3ed4ce890a6cd46f25dfc6c8b324096898e894c01000000000000000000"
                                               @"a65c6dc9d964e093e833374e7905849eef42f34000bc039f960f9e2d8c4d5edc6012096ba3f00117c42a2697").hexToData];
    block.blockNo = self.sampleBoundary.blockNo - BLOCK_DIFFICULTY_INTERVAL;
    return block;
}

- (void)testSPVSourcesAndRestartAtNewDifficultyBoundary {
    BTBlock *seed = self.sampleBoundary;
    NSDictionary *mempool = [self mempoolBlock:seed];
    NSDictionary *bither = @{@"ver": mempool[@"version"], @"block_no": @979776, @"prev_block": mempool[@"previousblockhash"],
                             @"mrkl_root": mempool[@"merkle_root"], @"time": mempool[@"timestamp"],
                             @"bits": mempool[@"bits"], @"nonce": mempool[@"nonce"]};
    NSMutableDictionary *chainInfo = bither.mutableCopy;
    chainInfo[@"height"] = @979776;
    chainInfo[@"hash"] = mempool[@"id"];
    NSMutableDictionary *bad = mempool.mutableCopy;
    bad[@"id"] = @"bad";
    NSArray *urls = @[@"https://mempool.space/api/blocks/tip/height", @"https://mempool.space/api/blocks/979776",
                      @"https://bc1.bithernet.com/api/v2/block/spv/one", @"https://blockchain.info/latestblock",
                      @"https://blockchain.info/block-height/979776?format=json"];
    NSArray *cases = @[
        @[@979781, @[mempool]],
        @[@980350, @[bad], bither],
        @[@980350, @[@{@"height": @(self.earlierBoundary.blockNo)}], @{@"block_no": NSNull.null},
          @{@"height": @980350}, @{@"blocks": @[@{@"main_chain": @NO}, chainInfo]}]
    ];
    for (NSArray *responses in cases) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            BlockUtil *util = [BlockUtil new];
            util.delegate = self;
            [defaults setDownloadSpvFinish:NO];
            [util setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            self.responses = responses;
            [util syncSpvBlock];
            [util syncSpvBlock];
            [self drainSPVQueue];
            XCTAssertEqualObjects(self.requests, [urls subarrayWithRange:NSMakeRange(0, responses.count)]);
            XCTAssertTrue(util.syncSpvFinish);
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            XCTAssertEqualObjects(reopened.lastBlock.blockHash, seed.blockHash);
            XCTAssertEqualObjects(reopened.spvCheckpoint.blockHash, seed.blockHash);
            [util setValue:reopened forKey:@"blockChain"];
            [defaults setDownloadSpvFinish:NO];
            [util syncSpvBlock];
            [self drainSPVQueue];
            XCTAssertTrue(util.syncSpvFinish);
            XCTAssertEqual(reopened.getBlockCount, 1);
            XCTAssertEqual(self.requests.count, responses.count);
        }];
    }
    XCTAssertEqual(self.failures, 0u);
    XCTAssertEqual(self.successes, 2 * cases.count);
}

- (void)testNewBoundaryNeedsSixConfirmationsForInitialLookup {
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        for (NSNumber *tip in @[@979776, @979780, @979781]) {
            NSNumber *expected = tip.intValue < 979781 ? @977760 : @979776;
            [self.requests removeAllObjects];
            NSDictionary *header = @{@"height": expected};
            self.responses = @[tip, @[header], @{@"height": tip}, @{@"blocks": @[header]}];
            for (NSNumber *source in @[@(SPVBlockSourceMempool), @(SPVBlockSourceBlockchain)]) {
                [[BitherApi instance] getSpvBlockFromSource:source.unsignedIntegerValue height:0 completion:^(NSDictionary *dict) {
                    XCTAssertEqualObjects(dict[@"height"], expected);
                }];
                XCTAssertTrue([self.requests.lastObject containsString:expected.stringValue]);
            }
            XCTAssertEqual(self.requests.count, 4u);
        }
    }];
}

- (void)testAllSPVSourcesFailAndRetry {
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BlockUtil *util = [BlockUtil new];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:NO];
        self.responses = @[NSNull.null, @[], @{@"height": @980350}, @{@"blocks": @[]}];
        [util syncSpvBlock];
        [self drainSPVQueue];
        XCTAssertEqual(self.failures, 1u);
        XCTAssertEqual(chain.getBlockCount, 0);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        [self.requests removeAllObjects];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [util syncSpvBlock];
        [self drainSPVQueue];
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)testCheckpointMustBeVerifiedAndCommittedBeforeCompletion {
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:YES]; // Older builds could leave a flag with an empty database.
        XCTAssertFalse(util.syncSpvFinish);

        BTBlock *seed = self.earlierBoundary;
        NSMutableData *wire = [seed.toDataWithHash mutableCopy];
        ((uint8_t *)wire.mutableBytes)[79] ^= 1;
        BTBlock *wrong = [BTBlock blockWithMessage:wire];
        wrong.blockNo = seed.blockNo;
        [util finishDownloadingBlock:wrong];
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertEqual(self.failures, 1u);
        [wrong setValue:seed.blockHash forKey:@"blockHash"];
        XCTAssertFalse([chain addSPVBlock:wrong]); // A supplied hash cannot override the serialized header.
        BTBlock *misplaced = self.earlierBoundary;
        misplaced.blockNo++;
        XCTAssertFalse([chain addSPVBlock:misplaced]);
        XCTAssertNil(chain.lastBlock);
        XCTAssertEqual(chain.getBlockCount, 0);

        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"create trigger fail_seed before insert on blocks begin select raise(abort,'seed write failed'); end"]);
        }];
        [util finishDownloadingBlock:seed];
        XCTAssertEqual(self.failures, 2u);
        XCTAssertEqual(self.successes, 0u);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertEqual(chain.getBlockCount, 0);
        XCTAssertNil(chain.lastBlock);

        [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue([db executeUpdate:@"drop trigger fail_seed"]); }];
        self.responses = @[@(seed.blockNo + 5), @[[self mempoolBlock:seed]]];
        [util syncSpvBlock];
        [self drainSPVQueue];
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
        XCTAssertEqual(chain.getBlockCount, 1);

        // Recover if the process exited between the SQLite commit and the preference write.
        [defaults setDownloadSpvFinish:NO];
        chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        [util finishDownloadingBlock:seed];
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(chain.getBlockCount, 1);
        XCTAssertEqual(self.successes, 2u);

        // Initialization retries must not move an existing wallet back to the checkpoint.
        BTBlock *next = [BTBlock blockWithMessage:(@"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e184101000000000000000000"
                                                  @"1e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22").hexToData];
        XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 1);
        XCTAssertTrue([chain addSPVBlock:seed]);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, next.blockHash);
        XCTAssertEqual(chain.getBlockCount, 2);
    }];
}

- (void)drainSPVQueue {
    XCTestExpectation *started = [self expectationWithDescription:@"process queued SPV initialization"];
    dispatch_async(dispatch_get_main_queue(), ^{ [started fulfill]; });
    [self waitForExpectationsWithTimeout:3 handler:nil];
}

- (void)testHeightRepairNeedsTheSameHeaderAndAnUnchangedSingleSeed {
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        BTBlock *wrong = self.sampleBoundary;
        wrong.blockNo -= BLOCK_DIFFICULTY_INTERVAL;
        XCTAssertTrue([chain addSPVBlock:wrong]);
        BTBlock *other = self.earlierBoundary;
        other.blockNo = self.sampleBoundary.blockNo;
        XCTAssertFalse([chain correctInitialBlock:other]);
        PeerRestartRecorder *manager = [PeerRestartRecorder new];
        manager.running = YES;
        BTBlock *candidate = self.sampleBoundary;
        manager.pendingHeightCheck = candidate;
        NSNotification *check = [NSNotification notificationWithName:BTPeerManagerCheckSPVHeightNotification
                object:manager userInfo:@{@"checkpoint": candidate}];
        BOOL wifi = defaults.getSyncBlockOnlyWifi;
        AppMode mode = [BTSettings instance].getAppMode;
        [defaults setSyncBlockOnlyWifi:NO];
        [[BTSettings instance] setAppMode:HOT];
        @try {
            BlockUtil *util = [BlockUtil new];
            [util setValue:chain forKey:@"blockChain"];
            NSMutableDictionary *incorrect = [self mempoolBlock:self.earlierBoundary].mutableCopy;
            incorrect[@"height"] = @(candidate.blockNo);
            self.responses = @[@[incorrect]];
            [util checkInitialHeight:check];
            XCTAssertNil(manager.confirmed);
            XCTAssertEqual(self.requests.count, 3u);
            [self.requests removeAllObjects];
            NSDictionary *m = [self mempoolBlock:candidate];
            self.responses = @[NSNull.null, @{@"block_no": m[@"height"], @"prev_block": m[@"previousblockhash"],
                @"mrkl_root": m[@"merkle_root"], @"ver": m[@"version"], @"time": m[@"timestamp"],
                @"bits": m[@"bits"], @"nonce": m[@"nonce"]}];
            [util checkInitialHeight:check];
            XCTAssertEqual(manager.confirmed, candidate);
            XCTAssertTrue([chain correctInitialBlock:manager.confirmed]);
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            XCTAssertEqual(reopened.spvCheckpoint.blockNo, candidate.blockNo);
            XCTAssertEqual(reopened.lastBlock.blockNo, candidate.blockNo);
            XCTAssertEqualObjects(reopened.lastBlock.blockHash, wrong.blockHash);
            [[walletClass(BTBlockProvider.class) instance] addBlock:self.earlierBoundary];
            XCTAssertFalse([reopened correctInitialBlock:wrong]);
            XCTAssertEqual(reopened.getBlockCount, 2);
        } @finally {
            [defaults setSyncBlockOnlyWifi:wifi];
            [[BTSettings instance] setAppMode:mode];
            if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
        }
    }];
}

- (void)testHeaderOffByOneNeedsPeerProofBeforeReplacingTheOnlyBlock {
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *boundary = self.earlierBoundary;
        BTBlock *wrong = [BTBlock blockWithMessage:(@"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e184101000000000000000000"
                @"1e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22").hexToData];
        wrong.blockNo = boundary.blockNo;
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        XCTAssertTrue([chain addSPVBlock:wrong]);
        BlockUtil *util = [BlockUtil new];
        [util setValue:chain forKey:@"blockChain"];
        PeerRestartRecorder *manager = [PeerRestartRecorder new];
        manager.running = YES;
        manager.pendingHeightCheck = wrong;
        NSNotification *check = [NSNotification notificationWithName:BTPeerManagerCheckSPVHeightNotification
                object:manager userInfo:@{@"checkpoint": wrong}];
        BOOL wifi = defaults.getSyncBlockOnlyWifi;
        AppMode mode = [BTSettings instance].getAppMode;
        [defaults setSyncBlockOnlyWifi:NO];
        [[BTSettings instance] setAppMode:HOT];
        @try {
            NSDictionary *m = [self mempoolBlock:boundary];
            NSDictionary *backup = @{@"block_no": m[@"height"], @"prev_block": m[@"previousblockhash"],
                @"mrkl_root": m[@"merkle_root"], @"ver": m[@"version"], @"time": m[@"timestamp"],
                @"bits": m[@"bits"], @"nonce": m[@"nonce"]};
            self.responses = @[@[[self mempoolBlock:wrong]], backup, @{@"blocks": @[@{
                @"height": m[@"height"], @"prev_block": m[@"previousblockhash"], @"mrkl_root": m[@"merkle_root"],
                @"ver": m[@"version"], @"time": m[@"timestamp"], @"bits": m[@"bits"], @"nonce": m[@"nonce"]}]}];
            [util checkInitialHeight:check];
            XCTAssertEqual(self.requests.count, 2u);
            XCTAssertNotNil(manager.verify);
            if (manager.verify) manager.verify(NO);
            XCTAssertEqual(self.requests.count, 3u);
            XCTAssertNil(manager.confirmed);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, wrong.blockHash);
            manager.pendingHeightCheck = nil;
            if (manager.verify) manager.verify(YES);
            XCTAssertNil(manager.confirmed);
            manager.pendingHeightCheck = wrong;
            if (manager.verify) manager.verify(YES);
            XCTAssertEqualObjects(manager.confirmed.blockHash, boundary.blockHash);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values ('confirmed',?)", @(wrong.blockNo)]));
            }];
            XCTAssertFalse([chain correctInitialBlock:manager.confirmed]);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, wrong.blockHash);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"delete from txs where tx_hash='confirmed'"]);
            }];
            XCTAssertTrue([chain correctInitialBlock:manager.confirmed]);
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            XCTAssertEqualObjects(reopened.spvCheckpoint.blockHash, boundary.blockHash);
            XCTAssertEqualObjects(reopened.lastBlock.toDataWithHash, boundary.toDataWithHash);
            XCTAssertEqual(reopened.getBlockCount, 1);
            XCTAssertEqual([reopened relayedBlockHeadersForMainChain:@[wrong]], 1);
            XCTAssertEqual(reopened.lastBlock.blockNo, boundary.blockNo + 1);
        } @finally {
            manager.verify = nil;
            [defaults setSyncBlockOnlyWifi:wifi];
            [[BTSettings instance] setAppMode:mode];
            if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
        }
    }];
}

- (void)testChoosingColdDuringTipLookupStopsBeforeBlockRequest {
    AppMode mode = [BTSettings instance].getAppMode;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
    Method fetch = class_getInstanceMethod(BitherApi.class, @selector(getSPVJSON:completion:));
    __block NSUInteger calls = 0;
    IMP stub = imp_implementationWithBlock(^(id receiver, NSString *url, void (^reply)(id)) {
        calls++;
        [[BTSettings instance] setAppMode:COLD];
        reply(@979777);
    });
    IMP original = method_setImplementation(fetch, stub);
    @try {
        __block BOOL finished = NO;
        [[BitherApi instance] getSpvBlockFromSource:SPVBlockSourceMempool height:0 completion:^(NSDictionary *dict) {
            XCTAssertNil(dict);
            finished = YES;
        }];
        XCTAssertTrue(finished);
        XCTAssertEqual(calls, 1u);
    } @finally {
        method_setImplementation(fetch, original);
        imp_removeBlock(stub);
        [[BTSettings instance] setAppMode:mode];
        if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
    }
}

- (void)testManualResetResumesAfterCheckpointCommitWithoutDelegate {
    BlockUtil *util = [BlockUtil new];
    PeerUtil *peers = [PeerUtil new];
    PeerRestartRecorder *recorder = [PeerRestartRecorder new];
    recorder.events = [NSMutableArray array];
    Method peer = class_getClassMethod(walletClass(BTPeerManager.class), @selector(instance));
    Method blocks = class_getClassMethod(BlockUtil.class, @selector(instance));
    Method resume = class_getClassMethod(PeerUtil.class, @selector(instance));
    IMP stub = imp_implementationWithBlock(^id(id receiver) { return recorder; });
    IMP wallet = imp_implementationWithBlock(^id(id receiver) { return util; });
    IMP oldPeer = method_setImplementation(peer, stub);
    IMP oldBlocks = method_setImplementation(blocks, wallet);
    IMP oldResume = method_setImplementation(resume, stub);
    AppMode mode = [BTSettings instance].getAppMode;
    [[BTSettings instance] setAppMode:HOT];
    @try {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
            [util setValue:chain forKey:@"blockChain"];
            self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
            for (int i = 0; i < 2; i++) {
                [defaults setDownloadSpvFinish:NO];
                [peers clearPeerAndRestart];
                XCTAssertFalse(util.syncSpvFinish);
                [self drainSPVQueue];
                XCTAssertTrue(util.syncSpvFinish);
                XCTAssertEqual(chain.getBlockCount, 1);
                XCTAssertEqualObjects(chain.lastBlock.blockHash, self.sampleBoundary.blockHash);
            }
            [peers clearPeerAndRestart];
            XCTAssertEqualObjects(recorder.events, (@[@"clear", @"resume", @"clear", @"resume", @"clear", @"start"]));
        }];
    } @finally {
        method_setImplementation(resume, oldResume);
        method_setImplementation(peer, oldPeer);
        method_setImplementation(blocks, oldBlocks);
        imp_removeBlock(stub);
        imp_removeBlock(wallet);
        if (mode == NoChoose) [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"app_mode"];
        else [[BTSettings instance] setAppMode:mode];
    }
}

- (void)testLegacyWalletReusesItsSQLiteBoundaryWithoutAnAPIRequest {
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *seed = self.sampleBoundary;
        seed.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
        BTBlock *next = [BTBlock blockWithMessage:(@"00c018202483cb1791d39852419134a112740c0c798d20ef67c000000000000000000000"
                                                  @"ff485d02f0ee946ab948aea67e0d1942867f5ee01457c8bd8712b3ac6d92e1c46ff51c6b09170217a8e28a03").hexToData];
        next.isMain = YES;
        next.blockNo = seed.blockNo + 1;
        [[walletClass(BTBlockProvider.class) instance] addBlock:next];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        XCTAssertNil(chain.spvCheckpoint);
        BlockUtil *util = [BlockUtil new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:YES];
        [util syncSpvBlock];
        [self drainSPVQueue];
        XCTAssertEqualObjects(chain.spvCheckpoint.blockHash, seed.blockHash);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, next.blockHash);
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)testRestoredDatabaseWaitsForProofOfItsPersistedTip {
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *tip = [BTBlock blockWithMessage:(@"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e184101000000000000000000"
                                                  @"1e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22").hexToData];
        tip.blockNo = self.earlierBoundary.blockNo + 1;
        tip.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:tip];
        // Cross the normal pruning threshold. Merely opening or rejecting this backup must preserve its rows.
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"with recursive heights(n) as (select 1 union all select n+1 from heights where n<5000) "
                         "insert into blocks(block_no,block_hash,block_root,block_ver,block_bits,block_nonce,block_time,block_prev,is_main) "
                         "select n,'abc'||replace(printf('%X',n),'0','G'),block_root,block_ver,block_bits,block_nonce,block_time,block_prev,1 "
                         "from heights cross join blocks where block_no=?", @(tip.blockNo)]));
        }];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:NO];
        BOOL wifi = defaults.getSyncBlockOnlyWifi;
        AppMode mode = [BTSettings instance].getAppMode;
        [defaults setSyncBlockOnlyWifi:NO];
        [[BTSettings instance] setAppMode:HOT];

        NSArray *page = @[[self mempoolBlock:self.sampleBoundary]];
        NSMutableDictionary *wrong = [self mempoolBlock:tip].mutableCopy;
        wrong[@"height"] = @(self.earlierBoundary.blockNo);
        NSDictionary *m = page.firstObject;
        NSDictionary *backup = @{@"block_no": m[@"height"], @"prev_block": m[@"previousblockhash"],
            @"mrkl_root": m[@"merkle_root"], @"ver": m[@"version"], @"time": m[@"timestamp"],
            @"bits": m[@"bits"], @"nonce": m[@"nonce"]};
        self.responses = @[@980350, page, @980350, page, backup, NSNull.null,
                           @980350, page, @977765, @[wrong], backup];
        __block BTBlock *candidate = nil;
        __block void (^reply)(BOOL) = nil;
        Method method = class_getInstanceMethod(walletClass(BTPeerManager.class), @selector(verifyRestoredTip:checkpoint:completion:));
        IMP verify = imp_implementationWithBlock(^(id manager, BTBlock *requested, BTBlock *checkpoint, void (^completion)(BOOL)) {
            candidate = checkpoint;
            XCTAssertEqualObjects(requested.blockHash, tip.blockHash);
            reply = [completion copy];
        });
        IMP original = method_setImplementation(method, verify);
        @try {
            for (NSUInteger attempt = 0; attempt < 3; attempt++) {
                [util syncSpvBlock];
                [util syncSpvBlock];
                [self drainSPVQueue];
                if (attempt == 0) {
                    void (^oldReply)(BOOL) = reply;
                    reply = nil;
                    [util syncSpvBlockAfterPeerReset:YES];
                    [self drainSPVQueue];
                    XCTAssertNotNil(oldReply);
                    if (oldReply) oldReply(YES);
                    XCTAssertEqual(self.successes, 0u);
                }
                XCTAssertNotNil(reply);
                XCTAssertFalse(util.syncSpvFinish);
                XCTAssertNil(chain.spvCheckpoint);
                XCTAssertNil([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"]);
                XCTAssertEqual(chain.getBlockCount, 5001);
                XCTAssertNil([chain getBlock:self.sampleBoundary.blockHash]);
                if (attempt == 1) {
                    [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue(([db executeUpdate:@"update blocks set block_no=block_no+1 where block_no=?", @(tip.blockNo)])); }];
                }
                if (attempt == 2) {
                    // A valid header at the wrong boundary passes the API checks but fails peer verification.
                    XCTAssertEqualObjects(candidate.blockHash, tip.blockHash);
                    void (^reject)(BOOL) = reply;
                    reply = nil;
                    if (reject) reject(NO);
                    XCTAssertNotNil(reply);
                    XCTAssertTrue([self.requests.lastObject containsString:@"bithernet"]);
                    XCTAssertNil(chain.spvCheckpoint);
                    XCTAssertEqual(self.failures, 2u);
                }
                XCTAssertEqualObjects(candidate.blockHash, self.sampleBoundary.blockHash);
                if (reply) reply(attempt != 0);
                reply = nil;
                if (attempt == 0) {
                    // Bither repeated the rejected header. Go straight to the last provider.
                    XCTAssertEqual(self.requests.count, 6u);
                    XCTAssertTrue([self.requests.lastObject containsString:@"blockchain.info"]);
                    XCTAssertEqual(self.failures, 1u);
                }
                if (attempt == 1) {
                    XCTAssertFalse(defaults.getDownloadSpvFinish);
                    [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue(([db executeUpdate:@"update blocks set block_no=block_no-1 where block_no=?", @(tip.blockNo + 1)])); }];
                }
            }
            XCTAssertTrue(util.syncSpvFinish);
            XCTAssertEqualObjects(chain.spvCheckpoint.blockHash, self.sampleBoundary.blockHash);
            XCTAssertEqual(chain.getBlockCount, 5001);
            XCTAssertEqual(self.successes, 1u);
            XCTAssertEqual(self.failures, 2u);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
            BTBlock *next = [BTBlock blockWithMessage:(@"00e016281f88f4b7d44cda00aee0636d4cc52e5fa40d3bcd90a300000000000000000000"
                                                       @"1d94b6699456192d35c49b0838b3d37b257f1e13f0ae4b283c5b54396e605c2f3d17096ba3f001172b2c468a").hexToData];
            XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 1);
            XCTAssertEqual(chain.lastBlock.blockNo, tip.blockNo + 1);
            XCTAssertEqual(chain.getBlockCount, 2);
        } @finally {
            method_setImplementation(method, original);
            imp_removeBlock(verify);
            [defaults setSyncBlockOnlyWifi:wifi];
            if (mode == NoChoose) [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"app_mode"];
            else [[BTSettings instance] setAppMode:mode];
        }
    }];
}

@end

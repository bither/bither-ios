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
#import "SendUtil.h"
#import "TransactionsUtil.h"
#import "BlockchairQueryAddressUnspentApi.h"
#import "BlockchairUnspentTxsApi.h"
#import "AppDelegate.h"
#import "HotViewController.h"
#import "BTAddress.h"
#import "BTAddressManager.h"
#import "BTBlockChain.h"
#import "BTBlockProvider.h"
#import "BTPeerManager.h"
#import "BTDatabaseManager.h"
#import "FMDatabaseAdditions.h"
#import "BTSettings.h"
#import "UserDefaultsUtil.h"
#import "Setting.h"
#import "ReloadTxSetting.h"
#import "DialogProgress.h"
#import "DialogAlert.h"
#import <sqlite3.h>

@interface Setting (SPVTests)
+ (Setting *)getNetworkSetting;
@end

typedef struct {
    NSUInteger attempts;
    BOOL onMainThread;
} LockedWalletReads;

static int recordLockedWalletRead(void *context, int retries) {
    LockedWalletReads *reads = context;
    reads->attempts++;
    reads->onMainThread |= NSThread.isMainThread;
    return 0; // Fail immediately instead of sleeping through SQLite's busy timeout.
}

// The app and its hosted test bundle both link the static pod. Exercise the same singletons as BlockUtil.
static Class walletClass(Class cls) {
    NSString *symbol = [@"OBJC_CLASS_$_" stringByAppendingString:NSStringFromClass(cls)];
    return (__bridge Class)dlsym(RTLD_MAIN_ONLY, symbol.UTF8String) ?: cls;
}

@interface BlockUtil (SPVTests)
- (void)checkInitialHeight:(NSNotification *)notification;
@end

@interface PeerUtil (SPVTests)
@property(readonly) BOOL observingInitialSync;
- (void)continuePeerStartup;
- (void)syncSpvFromBitcoinDone;
@end

@interface ReloadTxSetting (SyncTests)
- (void)reloadTx:(id)progress;
- (void)syncWallet:(DialogProgress *)progress restartPeers:(VoidBlock)restartPeers;
@end

// Keep the host's peer manager and wallet available while UIKit runs animations.
@interface ReloadTestPeers : PeerUtil
@property NSUInteger starts;
@property(strong) XCTestExpectation *started;
@end

@implementation ReloadTestPeers
- (void)continuePeerStartup {
    self.starts++;
    [self.started fulfill];
}
@end

@interface TestReloadSetting : ReloadTxSetting
@property NSUInteger attempts;
@property(copy) void (^request)(DialogProgress *, VoidBlock, ErrorHandler);
@end

@implementation TestReloadSetting
- (void)syncWallet:(DialogProgress *)progress restartPeers:(VoidBlock)restartPeers {
    // Stub only this synchronous call, never the wait for the retry button.
    Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
    IMP stub = imp_implementationWithBlock(^(id receiver, VoidBlock done, ErrorHandler fail, StringBlock loading) {
        self.attempts++;
        if (self.request) self.request(progress, done, fail);
        else if (self.attempts == 1) fail([NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
        else done();
    });
    IMP original = method_setImplementation(sync, stub);
    @try {
        [super syncWallet:progress restartPeers:restartPeers];
    } @finally {
        method_setImplementation(sync, original);
        imp_removeBlock(stub);
    }
}
@end

@interface BitherApi (SPVTests)
- (void)getSPVJSON:(NSString *)url completion:(void (^)(id json))completion;
@end

@interface TestSPVApi : BitherApi
@property(copy) void (^fetch)(NSString *url, void (^reply)(id));
@end

@implementation TestSPVApi
- (void)getSPVJSON:(NSString *)url completion:(void (^)(id))completion {
    self.fetch(url, completion);
}
@end

@interface PeerRestartRecorder : NSObject
@property int waitingTaskCount;
@property(copy) NSArray *allAddresses;
@property(strong) NSMutableArray *events;
@property BOOL running;
@property BOOL connected;
@property(copy) NSNumber *blocksRemainingForSend;
@property(nonatomic) BOOL doneSyncFromSPV;
@property BOOL readStoredSyncFlag;
@property BOOL syncSpvFinish;
@property BOOL checkpointSourcesUnavailable;
@property BOOL shouldShowSPVWarning;
@property BOOL explicitlyStopped;
@property BOOL isReady;
@property BOOL allSyncComplete;
@property(strong) BTHDAccount *hdAccountMonitored;
@property NetworkStatus currentReachabilityStatus;
@property(strong) BTBlock *confirmed;
@property(strong) BTBlock *pendingHeightCheck;
@property(copy) void (^verify)(BOOL);
@end

@implementation PeerRestartRecorder
// The hosted address screen may reload when the app finishes loading its wallet.
- (NSArray *)privKeyAddresses { return @[]; }
- (NSArray *)watchOnlyAddresses { return @[]; }
// An in-flight host handshake can still request a filter while the wallet is stubbed.
- (NSArray *)outs { return @[]; }
- (BOOL)hasHDMKeychain { return NO; }
- (BOOL)hasHDAccountHot { return NO; }
- (BOOL)hasHDAccountMonitored { return self.hdAccountMonitored != nil; }
- (BTHDAccount *)hdAccountHot { return nil; }
- (NSArray *)compressTxsForApi:(NSArray *)txs andAddress:(NSString *)address { return txs; }
- (NSArray *)compressTxsForApi:(NSArray *)txs andAddressArr:(NSArray *)addresses { return txs; }
- (BTHDAccount *)getHDAccountByHDAccountId:(int)accountId { return self.hdAccountMonitored; }
- (BOOL)doneSyncFromSPV {
    return self.readStoredSyncFlag ? [NSUserDefaults.standardUserDefaults boolForKey:@"bitheri_done_sync_from_spv"] : _doneSyncFromSPV;
}
- (void)confirmInitialBlock:(BTBlock *)block forHeightCheck:(BTBlock *)candidate {
    if (candidate == self.pendingHeightCheck) self.confirmed = block;
}
- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint completion:(void (^)(BOOL))completion {
    self.verify = completion;
}
- (void)publishTransaction:(BTTx *)transaction completion:(ErrorHandler)completion {
    [self.events addObject:@"publish"];
    completion(nil);
}
- (void)clearPeers { [self.events addObject:@"clear"]; }
- (void)refreshBloomFilterAndMempool { [self.events addObject:@"refresh"]; }
- (void)syncSpvBlock { [self.events addObject:@"download"]; }
- (BOOL)interruptSPVRestore { return NO; }
- (void)start { self.running = YES; [self.events addObject:@"start"]; }
- (void)stop { self.running = self.connected = NO; [self.events addObject:@"stop"]; }
- (void)spvInitializationFinished:(BOOL)success { [self.events addObject:success ? @"resume" : @"failed"]; }
@end

typedef NS_ENUM(NSUInteger, HistoryScenario) {
    HistoryConnected,
    HistoryPaused,
    HistoryPausedWithHD,
    HistoryPendingWrite,
    HistoryAdvancedTip,
    HistoryManualReload
};

@interface HistoryTestAddress : BTAddress
@property NSUInteger imported;
@property NSUInteger saves;
@end

@implementation HistoryTestAddress
- (NSString *)address { return @"test-address"; }
- (BOOL)initTxs:(NSArray *)txs {
    self.imported += txs.count;
    return YES;
}
- (void)updateSyncComplete { self.saves++; }
@end

@interface HistoryTestHDAccount : BTHDAccount
@property NSUInteger imported;
@end

@implementation HistoryTestHDAccount
- (NSInteger)getHDAccountId { return 1; }
- (BOOL)isSyncComplete { return self.imported > 0; }
- (BOOL)initTxs:(NSArray *)txs {
    self.imported += txs.count;
    return YES;
}
- (void)updateIssuedIndex:(int)index pathType:(PathType)pathType {}
- (void)supplyEnoughKeys:(BOOL)synced {}
@end

@interface AppDelegate (NetworkTests)
- (void)stopPeerWithFetch;
@end

@interface HotViewController (NetworkTests)
- (UILabel *)lblAlert;
- (void)showAlert:(NSString *)alert;
- (void)reachabilityChange:(NSNotification *)note;
@end

// Exercise the banner without loading the wallet tabs or starting their network requests.
@interface TestHotViewController : HotViewController
- (UILabel *)installAlertLabel;
@end

@implementation TestHotViewController
- (void)loadView { self.view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 640)]; }
- (void)initApp {}
- (UILabel *)installAlertLabel {
    UILabel *label = [UILabel new];
    [self.view addSubview:label];
    [self setValue:label forKey:@"lblAlert"];
    [self setValue:[walletClass(Reachability.class) reachabilityForInternetConnection] forKey:@"reachability"];
    return label;
}
@end

@interface BlockUtilTest : XCTestCase <DowloadSpvDelegate>
@property(strong) BTAddress *sendingAddress;
@property NSUInteger successes;
@property NSUInteger failures;
@property(copy) NSArray *responses;
@property(strong) NSMutableArray *requests;
@property(atomic) BOOL readingStoredWallet;
@property(copy) NSString *walletDatabasePath;
@end

@implementation BlockUtilTest

static BOOL resumeHostPeers;

+ (void)setUp {
    [super setUp];
    // Let a fresh host finish presenting the initial storyboard before stubbing singletons.
    NSPredicate *ready = [NSPredicate predicateWithBlock:^BOOL(id object, NSDictionary *bindings) {
        UIViewController *root = [(AppDelegate *)UIApplication.sharedApplication.delegate window].rootViewController;
        return root != nil && ![root isMemberOfClass:UIViewController.class];
    }];
    XCTNSPredicateExpectation *presented = [[XCTNSPredicateExpectation alloc] initWithPredicate:ready object:nil];
    XCTWaiterResult loaded = [XCTWaiter waitForExpectations:@[presented] timeout:8];
    XCTAssertEqual(loaded, XCTWaiterResultCompleted);
    // Invalidate outstanding callbacks and keep the host's own initializer busy
    // so a foreground resume cannot start a new download against a test wallet.
    [[BlockUtil instance] setValue:[NSMutableSet set] forKey:@"spvRequest"];

    // A returning host can already be downloading blocks. Drain its callbacks before replacing singletons.
    BTPeerManager *host = [walletClass(BTPeerManager.class) instance];
    resumeHostPeers = host.running;
    [host stop];
    XCTestExpectation *idle = [[XCTestExpectation alloc] initWithDescription:@"host peer queue drained"];
    [host afterPendingPeerTasks:^{
        dispatch_async(dispatch_get_main_queue(), ^{ [idle fulfill]; });
    }];
    XCTAssertEqual([XCTWaiter waitForExpectations:@[idle] timeout:8], XCTWaiterResultCompleted);
}

+ (void)tearDown {
    [[BlockUtil instance] setValue:nil forKey:@"spvRequest"];
    if (resumeHostPeers) [[PeerUtil instance] startPeer];
    [super tearDown];
}

- (void)success { self.successes++; }
- (void)error { self.failures++; }

- (void)retireTestWallet:(BlockUtil *)blocks recorder:(PeerRestartRecorder *)recorder {
    // A queued host startup must not pick up the next fixture's database or API.
    [blocks setValue:[NSMutableSet set] forKey:@"spvRequest"];
    blocks.delegate = nil;
    recorder.verify = nil;
}

- (void)withHotPeers:(void (^)(PeerUtil *, PeerRestartRecorder *))test {
    PeerRestartRecorder *recorder = [PeerRestartRecorder new];
    recorder.events = [NSMutableArray array];
    recorder.running = recorder.connected = YES;
    recorder.isReady = YES;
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
    PeerUtil *localPeers = [PeerUtil new];
    @try {
        [[BTSettings instance] setAppMode:HOT];
        [defaults setSyncBlockOnlyWifi:YES];
        test(localPeers, recorder);
    } @finally {
        [NSNotificationCenter.defaultCenter removeObserver:localPeers name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
        method_setImplementation(peer, oldPeer);
        method_setImplementation(blocks, oldBlocks);
        method_setImplementation(addresses, oldAddresses);
        imp_removeBlock(stub);
        [defaults setSyncBlockOnlyWifi:wifi];
        [[BTSettings instance] setAppMode:mode];
        if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
    }
}

- (void)withSendPeers:(void (^)(PeerUtil *, PeerRestartRecorder *))test {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        // The host can start its notifier while the send check pumps the main run loop.
        Method network = class_getInstanceMethod(walletClass(Reachability.class), @selector(currentReachabilityStatus));
        Method util = class_getClassMethod(PeerUtil.class, @selector(instance));
        IMP getNetwork = imp_implementationWithBlock(^NetworkStatus(id receiver) { return recorder.currentReachabilityStatus; });
        IMP getUtil = imp_implementationWithBlock(^id(id receiver) { return peers; });
        IMP oldNetwork = method_setImplementation(network, getNetwork);
        IMP oldUtil = method_setImplementation(util, getUtil);
        @try {
            recorder.connected = recorder.running = NO;
            recorder.currentReachabilityStatus = ReachableViaWiFi;
            self.sendingAddress = [BTAddress new];
            self.sendingAddress.isSyncComplete = YES;
            test(peers, recorder);
        } @finally {
            method_setImplementation(util, oldUtil);
            method_setImplementation(network, oldNetwork);
            imp_removeBlock(getUtil);
            imp_removeBlock(getNetwork);
        }
    }];
}

- (NSMutableArray<NSString *> *)tapBlockedSend {
    NSMutableArray *messages = [NSMutableArray array];
    XCTAssertFalse([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *tip) {
        XCTAssertTrue(NSThread.isMainThread);
        [messages addObject:tip];
    }]);
    XCTAssertEqual(messages.count, 1u); // Feedback must not wait for peer startup.
    return messages;
}

- (NSString *)blockedSendMessage {
    NSArray *messages = [self tapBlockedSend];
    [self drainSPVQueue];
    XCTAssertEqual(messages.count, 1u);
    return messages.firstObject;
}

#ifdef ERR_TX_MISSING_CHANGE_ADDRESS_CODE
- (void)testMissingChangeAddressShowsGenericSendFailure {
    NSError *error = [NSError errorWithDomain:ERROR_DOMAIN code:ERR_TX_MISSING_CHANGE_ADDRESS_CODE userInfo:nil];
    XCTAssertEqualObjects([TransactionsUtil getCompleteTxForError:error], NSLocalizedString(@"Send failed.", nil));
}
#endif

- (void)testSendWithoutVerifiedPeersRestartsOnlyEligibleConnections {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected", nil));
        XCTAssertEqualObjects(recorder.events, (@[@"start"]));
        recorder.connected = YES;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"no_sync_complete", nil));
        recorder.blocksRemainingForSend = @1;
        XCTAssertNotNil(self.blockedSendMessage);
        recorder.blocksRemainingForSend = @0;
        XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) { XCTFail(@"%@", message); }]);
        XCTAssertEqualObjects(recorder.events, (@[@"start"]));

        recorder.blocksRemainingForSend = nil;
        recorder.connected = NO;
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        recorder.syncSpvFinish = NO;
        XCTAssertTrue(recorder.running);
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected_scan", nil));
        XCTAssertFalse(recorder.running); // Wi-Fi only.
        [peers stopPeer];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [recorder.events removeAllObjects];
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected", nil));
        XCTAssertEqual(recorder.events.count, 0u);
    }];
}

- (void)testSendShowsNewSyncProgressOnlyOnTheNextTap {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.running = YES;
        NSArray *messages = [self tapBlockedSend];
        NSString *search = NSLocalizedString(@"tip_no_peers_connected_scan", nil);
        XCTAssertEqualObjects(messages, @[search]);
        recorder.connected = YES;
        recorder.blocksRemainingForSend = @10;
        [self drainSPVQueue];
        NSString *progress = [NSString stringWithFormat:NSLocalizedString(@"tip_sync_block_height", nil), @10];
        XCTAssertEqualObjects(messages, @[search]);
        XCTAssertEqualObjects(self.blockedSendMessage, progress);
    }];
}

- (void)testSendGivesImmediateFeedbackAndRequiresNewTapAfterVerification {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        NSMutableArray *messages = [NSMutableArray array];
        XCTAssertFalse([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
            XCTAssertEqual(recorder.events.count, 0u);
            [messages addObject:message];
        }]);
        NSString *noPeers = NSLocalizedString(@"tip_no_peers_connected", nil);
        XCTAssertEqualObjects(messages, @[noPeers]);
        XCTAssertEqualObjects(recorder.events, @[@"start"]);
        recorder.connected = YES;
        recorder.blocksRemainingForSend = @0;
        [self drainSPVQueue];
        XCTAssertEqualObjects(messages, @[noPeers]);
        XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
            XCTFail(@"%@", message);
        }]);
    }];
}

- (void)testSendDoesNotRepeatUnchangedFeedbackWithinOneTap {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.running = YES;
        NSArray *first = [self tapBlockedSend];
        NSArray *second = [self tapBlockedSend];
        [self drainSPVQueue];
        XCTAssertEqualObjects(first, @[NSLocalizedString(@"tip_no_peers_connected_scan", nil)]);
        XCTAssertEqualObjects(second, first);

        recorder.connected = YES;
        NSArray *verifying = [self tapBlockedSend];
        [self drainSPVQueue];
        XCTAssertEqualObjects(verifying, @[NSLocalizedString(@"no_sync_complete", nil)]);
    }];
}

- (void)testSendRetriesRunningManagerAndChecksOnlyTheSendingAddress {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.running = YES;
        recorder.allSyncComplete = NO;
        self.sendingAddress.isSyncComplete = NO;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected_scan", nil));
        XCTAssertEqualObjects(recorder.events, (@[@"start"])); // Retry on the existing manager, no stop.
        recorder.connected = YES;
        recorder.blocksRemainingForSend = @0;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"no_sync_complete", nil));
        self.sendingAddress.isSyncComplete = YES;
        XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
            XCTFail(@"%@", message);
        }]);
        XCTAssertEqualObjects(recorder.events, (@[@"start"]));
    }];
}

- (void)testUnverifiedWalletIgnoresLateSyncCompletionAndStopsStalePeers {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.syncSpvFinish = NO;
        [peers syncSpvFromBitcoinDone];
        XCTAssertEqual(recorder.events.count, 0u);
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertEqualObjects(recorder.events, @[@"stop"]);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testPublishRechecksSPVAfterSendConfirmation {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.connected = recorder.running = YES;
        recorder.blocksRemainingForSend = @0;
        XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
            XCTFail(@"%@", message);
        }]);
        recorder.syncSpvFinish = NO;
        BTTx *tx = [BTTx new];
        __block NSError *failure = nil;
        [SendUtil publishTransaction:tx completion:^(NSError *error) { failure = error; }];
        XCTAssertEqual(failure.code, SPVNotReadyError);
        XCTAssertEqual(recorder.events.count, 0u);

        recorder.syncSpvFinish = YES;
        [SendUtil publishTransaction:tx completion:^(NSError *error) { XCTAssertNil(error); }];
        XCTAssertEqualObjects(recorder.events, @[@"publish"]);
    }];
}

- (void)testAllowedNetworkChangeKeepsSendReconnectRunning {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [[UserDefaultsUtil instance] setSyncBlockOnlyWifi:NO];
        recorder.running = YES;
        recorder.allSyncComplete = NO;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected_scan", nil));
        XCTAssertEqualObjects(recorder.events, (@[@"start"]));

        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [peers networkChanged:recorder.currentReachabilityStatus];
        XCTAssertTrue(recorder.running);
        XCTAssertEqualObjects(recorder.events, (@[@"start", @"start"]));

        recorder.connected = YES;
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertEqualObjects(recorder.events, (@[@"start", @"start"]));
    }];
}

- (void)testSendRetriesMissingSPVBlockAndWaitsForPeerStartup {
    self.readingStoredWallet = YES;
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            BlockUtil *blocks = [BlockUtil new];
            [blocks setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            Method instance = class_getClassMethod(BlockUtil.class, @selector(instance));
            IMP useWallet = imp_implementationWithBlock(^id(id receiver) { return blocks; });
            IMP original = method_setImplementation(instance, useWallet);
            @try {
                [defaults setDownloadSpvFinish:YES]; // Stale preference, empty block database.
                recorder.currentReachabilityStatus = ReachableViaWWAN;
                XCTAssertFalse(blocks.canOpenHotWallet);
                recorder.currentReachabilityStatus = ReachableViaWiFi;
                recorder.readStoredSyncFlag = YES;
                recorder.allSyncComplete = NO;
                [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
                self.responses = @[];
                NSArray *failed = [self tapBlockedSend];
                [self waitForStoredWalletRead:blocks];
                [self drainSPVQueue];
                NSString *noPeers = NSLocalizedString(@"tip_no_peers_connected", nil);
                XCTAssertEqualObjects(failed, @[noPeers]);
                XCTAssertEqual(self.requests.count, 3u);
                XCTAssertFalse(blocks.syncSpvFinish);
                XCTAssertFalse(recorder.doneSyncFromSPV);
                XCTAssertFalse(recorder.running);

                [self.requests removeAllObjects];
                [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
                self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
                NSArray *first = [self tapBlockedSend];
                NSArray *second = [self tapBlockedSend];
                XCTAssertEqualObjects(first, @[noPeers]);
                XCTAssertEqualObjects(second, @[noPeers]);
                XCTAssertFalse(recorder.running);
                [self waitForStoredWalletRead:blocks];
                [self drainSPVQueue];
                // Both taps share startup without receiving another message.
                XCTAssertEqualObjects(first, @[noPeers]);
                XCTAssertEqualObjects(second, @[noPeers]);
                XCTAssertTrue(blocks.syncSpvFinish);
                XCTAssertFalse(recorder.doneSyncFromSPV);
                XCTAssertEqual(self.requests.count, 2u);
                XCTAssertTrue(recorder.running);
            } @finally {
                [self retireTestWallet:blocks recorder:recorder];
                method_setImplementation(instance, original);
                imp_removeBlock(useWallet);
            }
        }];
    }];
}

- (void)testSendResumesHeaderSyncAfterInterruptedCheckpointSave {
    self.readingStoredWallet = YES;
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        XCTAssertTrue([[walletClass(Reachability.class) reachabilityForInternetConnection] respondsToSelector:@selector(startNotifier)]);
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
            XCTAssertTrue([chain addSPVBlock:self.sampleBoundary]);
            // Reopen after SQLite committed the block but before the download flag was saved.
            [defaults setDownloadSpvFinish:NO];
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
            recorder.readStoredSyncFlag = YES;
            recorder.allSyncComplete = NO;
            BlockUtil *blocks = [BlockUtil new];
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            [blocks setValue:reopened forKey:@"blockChain"];
            Method instance = class_getClassMethod(BlockUtil.class, @selector(instance));
            Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
            IMP useWallet = imp_implementationWithBlock(^id(id receiver) { return blocks; });
            IMP wallet = imp_implementationWithBlock(^(id receiver, VoidBlock done, ErrorHandler fail, StringBlock loading) {
                [recorder.events addObject:@"sync"];
                fail([NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
            });
            IMP original = method_setImplementation(instance, useWallet);
            IMP oldSync = method_setImplementation(sync, wallet);
            @try {
                NSArray *messages = [self tapBlockedSend];
                [self waitForStoredWalletRead:blocks];
                [self drainSPVQueue];
                XCTAssertEqualObjects(messages, @[NSLocalizedString(@"tip_no_peers_connected", nil)]);
                XCTAssertTrue(blocks.syncSpvFinish);
                XCTAssertFalse(recorder.doneSyncFromSPV);
                XCTAssertTrue(recorder.running);
                XCTAssertFalse([recorder.events containsObject:@"sync"]);
                XCTAssertEqual(self.requests.count, 0u);
                XCTAssertEqual(reopened.getBlockCount, 1);
                XCTAssertEqualObjects(reopened.lastBlock.blockHash, self.sampleBoundary.blockHash);
            } @finally {
                [self retireTestWallet:blocks recorder:recorder];
                method_setImplementation(sync, oldSync);
                method_setImplementation(instance, original);
                imp_removeBlock(wallet);
                imp_removeBlock(useWallet);
            }
        }];
    }];
}

- (void)testSendRecoveryRespectsNetworkChangesAndExplicitStopDuringDownload {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        for (NSNumber *stop in @[@NO, @YES]) {
            recorder.running = NO;
            recorder.syncSpvFinish = NO;
            recorder.currentReachabilityStatus = ReachableViaWiFi;
            [recorder.events removeAllObjects];
            NSArray *messages = [self tapBlockedSend];
            XCTAssertEqualObjects(recorder.events.lastObject, @"download");
            if (stop.boolValue) [peers stopPeer];
            else recorder.currentReachabilityStatus = ReachableViaWWAN;
            recorder.syncSpvFinish = YES;
            [peers spvInitializationFinished:YES];
            [self drainSPVQueue];
            XCTAssertEqualObjects(messages, @[NSLocalizedString(@"tip_no_peers_connected", nil)]);
            XCTAssertFalse(recorder.running);
            [peers networkChanged:ReachableViaWiFi];
            XCTAssertEqual(recorder.running, !stop.boolValue);
        }
    }];
}

- (void)checkRecoveredPeerWithWalletSyncSuccess:(BOOL)success {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.allSyncComplete = recorder.doneSyncFromSPV = NO;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected", nil));
        XCTAssertTrue(recorder.running);
        recorder.connected = recorder.doneSyncFromSPV = YES;
        recorder.blocksRemainingForSend = @0;
        [recorder.events removeAllObjects];
        Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
        IMP wallet = imp_implementationWithBlock(^(id receiver, VoidBlock done, ErrorHandler fail, StringBlock loading) {
            [recorder.events addObject:@"sync"];
            if (success) {
                recorder.allSyncComplete = YES;
                done();
            } else {
                fail([NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
            }
        });
        IMP original = method_setImplementation(sync, wallet);
        @try {
            // Deliver to this wallet only. A global notification also wakes the host wallet.
            XCTAssertTrue(peers.observingInitialSync);
            [peers syncSpvFromBitcoinDone];
            XCTAssertFalse(peers.observingInitialSync);
            XCTAssertEqualObjects(recorder.events, (success ? @[@"sync", @"refresh"] : @[@"sync"]));
            XCTAssertTrue(recorder.connected);
            XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
                XCTFail(@"%@", message);
            }]);
            self.sendingAddress.isSyncComplete = NO;
            XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"no_sync_complete", nil));
        } @finally {
            method_setImplementation(sync, original);
            imp_removeBlock(wallet);
        }
    }];
}

- (void)testRecoveredPeerRemainsAvailableWhileOtherAddressesSync {
    [self checkRecoveredPeerWithWalletSyncSuccess:NO];
    [self checkRecoveredPeerWithWalletSyncSuccess:YES];
}

- (void)testSendGivesFeedbackBeforeOtherAddressesFinishSyncing {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.allSyncComplete = NO;
        __block VoidBlock succeed;
        __block ErrorHandler fail;
        __block XCTestExpectation *started;
        Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
        IMP wallet = imp_implementationWithBlock(^(id receiver, VoidBlock done, ErrorHandler error, StringBlock loading) {
            succeed = done;
            fail = error;
            [started fulfill];
        });
        IMP original = method_setImplementation(sync, wallet);
        @try {
            for (NSNumber *success in @[@NO, @YES]) {
                started = [self expectationWithDescription:@"synchronize the other address"];
                NSArray *messages = [self tapBlockedSend];
                NSString *noPeers = NSLocalizedString(@"tip_no_peers_connected", nil);
                XCTAssertEqualObjects(messages, @[noPeers]);
                [self waitForExpectations:@[started] timeout:3];
                XCTAssertFalse(recorder.running);
                if (success.boolValue) {
                    recorder.allSyncComplete = YES;
                    succeed();
                } else {
                    fail([NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
                }
                [self drainSPVQueue];
                XCTAssertEqual(recorder.running, success.boolValue);
                XCTAssertEqualObjects(messages, @[noPeers]);
            }
        } @finally {
            method_setImplementation(sync, original);
            imp_removeBlock(wallet);
        }
    }];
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

- (void)testHDNetworkResumeChecksOffMainAndRetriesAfterDatabaseUnlock {
    self.walletDatabasePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    self.readingStoredWallet = YES;
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            __block LockedWalletReads reads = {0};
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:[[walletClass(BTDatabaseManager.class) instance] valueForKey:@"hdAccountAddressSql"]]);
                XCTAssertTrue([db executeUpdate:@"insert into hd_account_addresses "
                               "(hd_account_id,path_type,address_index,is_issued,address,pub,is_synced) "
                               "values (1,0,0,0,'hd','pub',0)"]);
                sqlite3_busy_handler(db.sqliteHandle, recordLockedWalletRead, &reads);
            }];
            BTAddressManager *wallet = [walletClass(BTAddressManager.class) new];
            wallet.isReady = YES;
            BTHDAccount *account = [walletClass(BTHDAccount.class) new];
            [account setValue:@1 forKey:@"hdAccountId"];
            [wallet setValue:account forKey:@"_hdAccountMonitored"];
            XCTAssertFalse(wallet.allSyncComplete);
            Method addresses = class_getClassMethod(walletClass(BTAddressManager.class), @selector(instance));
            IMP stub = imp_implementationWithBlock(^id(id receiver) { return wallet; });
            IMP original = method_setImplementation(addresses, stub);
            FMDatabase *writer = [FMDatabase databaseWithPath:queue.path];
            @try {
                recorder.running = YES;
                [peers networkChanged:NotReachable];
                XCTAssertTrue([writer open]);
                XCTAssertTrue([writer executeUpdate:@"begin exclusive"]);
                XCTestExpectation *checked = [self expectationWithDescription:@"locked wallet check finished"];
                [peers setValue:^{ [checked fulfill]; } forKey:@"pendingSendCheck"];
                [peers networkChanged:ReachableViaWiFi];
                [self waitForExpectations:@[checked] timeout:3];
                XCTAssertGreaterThan(reads.attempts, 0u);
                XCTAssertFalse(reads.onMainThread);
                XCTAssertFalse(recorder.running);
                [writer rollback];
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue([db executeUpdate:@"update hd_account_addresses set is_synced=1"]);
                }];
                // Lose Wi-Fi before the background result reaches main, even before notification.
                XCTestExpectation *paused = [self expectationWithDescription:@"rechecked network"];
                [peers setValue:^{ [paused fulfill]; } forKey:@"pendingSendCheck"];
                [peers networkChanged:ReachableViaWiFi];
                recorder.currentReachabilityStatus = ReachableViaWWAN;
                [self waitForExpectations:@[paused] timeout:3];
                XCTAssertFalse(recorder.running);
                recorder.currentReachabilityStatus = ReachableViaWiFi;
                // A busy FMDB queue must not block the reachability callback on main.
                XCTestExpectation *busy = [self expectationWithDescription:@"transaction queue occupied"];
                dispatch_semaphore_t release = dispatch_semaphore_create(0);
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [queue inDatabase:^(FMDatabase *db) {
                        [busy fulfill];
                        long result = dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
                        XCTAssertEqual(result, 0L, @"Network recovery waited on the transaction queue");
                    }];
                });
                [self waitForExpectations:@[busy] timeout:3];
                XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
                [peers networkChanged:ReachableViaWiFi];
                XCTAssertFalse(recorder.running);
                dispatch_semaphore_signal(release);
                [self waitForExpectations:@[started] timeout:3];
                XCTAssertTrue(recorder.running);
                [peers networkChanged:NotReachable];
                [peers networkChanged:ReachableViaWiFi];
                [peers stopPeer];
                XCTAssertNil([peers valueForKey:@"pendingHDCheck"]);
                XCTAssertFalse(recorder.running);
            } @finally {
                [writer close];
                [queue inDatabase:^(FMDatabase *db) { sqlite3_busy_handler(db.sqliteHandle, NULL, NULL); }];
                method_setImplementation(addresses, original);
                imp_removeBlock(stub);
            }
        }];
    }];
}

- (void)testActiveWalletResetResumesTransactionSyncOnAllowedNetwork {
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        Method network = class_getInstanceMethod(walletClass(Reachability.class), @selector(currentReachabilityStatus));
        Method sync = class_getClassMethod(TransactionsUtil.class, @selector(syncWallet:andErrorCallBack:addressTxLoading:));
        __block XCTestExpectation *resumed;
        IMP reachability = imp_implementationWithBlock(^NetworkStatus(id receiver) { return recorder.currentReachabilityStatus; });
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

- (void)finishFetchInState:(UIApplicationState)state {
    UIApplication *app = UIApplication.sharedApplication;
    Method appState = class_getInstanceMethod(app.class, @selector(applicationState));
    IMP getState = imp_implementationWithBlock(^UIApplicationState(id receiver) { return state; });
    IMP oldState = method_setImplementation(appState, getState);
    @try {
        [(AppDelegate *)app.delegate stopPeerWithFetch];
    } @finally {
        method_setImplementation(appState, oldState);
        imp_removeBlock(getState);
    }
}

- (void)testBackgroundFetchStopsPendingRetriesAndNetworkResumeOnlyInBackground {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.running = YES;
        [self finishFetchInState:UIApplicationStateActive];
        XCTAssertTrue(recorder.running);
        [peers networkChanged:NotReachable];
        [self finishFetchInState:UIApplicationStateBackground];
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertFalse(recorder.running);
        recorder.running = YES;
        [self finishFetchInState:UIApplicationStateBackground];
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testOfflineBannerClearsOnRestoreAndPreservesSyncText {
    id hostRequest = [[BlockUtil instance] valueForKey:@"spvRequest"];
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        TestHotViewController *controller = [TestHotViewController new];
        UILabel *label = [UILabel new];
        [controller.view addSubview:label];
        [controller setValue:label forKey:@"lblAlert"];
        [controller setValue:recorder forKey:@"reachability"];
        @try {
            recorder.currentReachabilityStatus = NotReachable;
            [controller showAlert:nil];
            XCTAssertEqualObjects(label.text, NSLocalizedString(@"tip_network_error", nil));
            XCTAssertFalse(label.hidden);
            recorder.currentReachabilityStatus = ReachableViaWWAN;
            [controller reachabilityChange:nil];
            XCTAssertTrue(label.hidden);
            recorder.currentReachabilityStatus = NotReachable;
            [controller showAlert:@"syncing"];
            recorder.currentReachabilityStatus = ReachableViaWiFi;
            [controller reachabilityChange:nil];
            XCTAssertEqualObjects(label.text, @"syncing");
            XCTAssertFalse(label.hidden);
        } @finally {
            [controller setValue:nil forKey:@"reachability"];
        }
    }];
    XCTAssertEqual(hostRequest, [[BlockUtil instance] valueForKey:@"spvRequest"]);
}

- (void)withWalletDatabase:(void (^)(FMDatabaseQueue *, UserDefaultsUtil *))test {
    BTDatabaseManager *manager = [walletClass(BTDatabaseManager.class) instance];
    FMDatabaseQueue *queue = [FMDatabaseQueue databaseQueueWithPath:self.walletDatabasePath ?: @":memory:"];
    [queue inDatabase:^(FMDatabase *db) {
        XCTAssertTrue([db executeUpdate:[manager valueForKey:@"blocksSql"]]);
        XCTAssertTrue([db executeUpdate:[manager valueForKey:@"txsSql"]]);
    }];

    // Legacy wallet recovery also reads the test database on a worker.
    NSThread *testThread = NSThread.currentThread;
    Method method = class_getInstanceMethod(manager.class, @selector(getTxDbQueue));
    IMP original = method_getImplementation(method);
    IMP isolated = imp_implementationWithBlock(^FMDatabaseQueue *(id receiver) {
        if (NSThread.currentThread == testThread || self.readingStoredWallet) return queue;
        return ((FMDatabaseQueue *(*)(id, SEL))original)(receiver, @selector(getTxDbQueue));
    });
    UserDefaultsUtil *defaults = [UserDefaultsUtil instance];
    BOOL previousFlag = defaults.getDownloadSpvFinish;
    id previousSync = [NSUserDefaults.standardUserDefaults objectForKey:@"bitheri_done_sync_from_spv"];
    NSString *key = @"bitheri.mainnet.spvCheckpoint.v1";
    NSData *previousCheckpoint = [NSUserDefaults.standardUserDefaults dataForKey:key];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    self.requests = [NSMutableArray array];
    // A pending host request fetches the boundary on the same API object that
    // fetched the height. Give the test its own instance and leave that object alone.
    TestSPVApi *api = [TestSPVApi new];
    api.fetch = ^(NSString *url, void (^reply)(id)) {
        NSUInteger index = self.requests.count;
        [self.requests addObject:url];
        id response = index < self.responses.count ? self.responses[index] : nil;
        reply(response == NSNull.null ? nil : response);
    };
    Method instance = class_getClassMethod(BitherApi.class, @selector(instance));
    IMP originalApi = method_getImplementation(instance);
    IMP stub = imp_implementationWithBlock(^id(id receiver) {
        if (NSThread.currentThread == testThread) return api;
        return ((id (*)(id, SEL))originalApi)(receiver, @selector(instance));
    });
    method_setImplementation(instance, stub);
    method_setImplementation(method, isolated);
    @try {
        test(queue, defaults);
    } @finally {
        method_setImplementation(instance, originalApi);
        imp_removeBlock(stub);
        [NSUserDefaults.standardUserDefaults setObject:previousCheckpoint forKey:key];
        method_setImplementation(method, original);
        imp_removeBlock(isolated);
        [defaults setDownloadSpvFinish:previousFlag];
        [NSUserDefaults.standardUserDefaults setObject:previousSync forKey:@"bitheri_done_sync_from_spv"];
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

- (BTBlock *)firstAfterEarlierBoundary {
    BTBlock *block = [BTBlock blockWithMessage:(@"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e184101000000000000000000"
                                                @"1e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22").hexToData];
    block.blockNo = self.earlierBoundary.blockNo + 1;
    block.isMain = YES;
    return block;
}

- (BTBlock *)secondAfterEarlierBoundary {
    return [BTBlock blockWithMessage:(@"00e016281f88f4b7d44cda00aee0636d4cc52e5fa40d3bcd90a300000000000000000000"
                                      @"1d94b6699456192d35c49b0838b3d37b257f1e13f0ae4b283c5b54396e605c2f3d17096ba3f001172b2c468a").hexToData];
}

- (void)testSPVSourcesAndRestartAtNewDifficultyBoundary {
    self.readingStoredWallet = YES;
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
            [self waitForStoredWalletRead:util];
            XCTAssertEqualObjects(self.requests, [urls subarrayWithRange:NSMakeRange(0, responses.count)]);
            XCTAssertTrue(util.syncSpvFinish);
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            XCTAssertEqualObjects(reopened.lastBlock.blockHash, seed.blockHash);
            XCTAssertEqualObjects(reopened.spvCheckpoint.blockHash, seed.blockHash);
            [util setValue:reopened forKey:@"blockChain"];
            [defaults setDownloadSpvFinish:NO];
            [util syncSpvBlock];
            [self waitForStoredWalletRead:util];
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
    self.readingStoredWallet = YES;
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BlockUtil *util = [BlockUtil new];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:NO];
        self.responses = @[NSNull.null, @[], @{@"height": @980350}, @{@"blocks": @[]}];
        [util syncSpvBlock];
        [self waitForStoredWalletRead:util];
        XCTAssertEqual(self.failures, 1u);
        XCTAssertEqual(chain.getBlockCount, 0);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        [self.requests removeAllObjects];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [util syncSpvBlock];
        [self waitForStoredWalletRead:util];
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)testCheckpointMustBeVerifiedAndCommittedBeforeCompletion {
    self.readingStoredWallet = YES;
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:YES]; // Older builds could leave a flag with an empty database.
        XCTAssertFalse(util.syncSpvFinish);

        void (^download)(BTBlock *) = ^(BTBlock *block) {
            [self.requests removeAllObjects];
            self.responses = @[@(block.blockNo + 5), @[[self mempoolBlock:block]]];
            [util syncSpvBlock];
            [self waitForStoredWalletRead:util];
        };
        BTBlock *seed = self.earlierBoundary;
        NSMutableData *wire = [seed.toDataWithHash mutableCopy];
        ((uint8_t *)wire.mutableBytes)[79] ^= 1;
        BTBlock *wrong = [BTBlock blockWithMessage:wire];
        wrong.blockNo = seed.blockNo;
        download(wrong);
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
        download(seed);
        XCTAssertEqual(self.failures, 2u);
        XCTAssertEqual(self.successes, 0u);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertEqual(chain.getBlockCount, 0);
        XCTAssertNil(chain.lastBlock);

        [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue([db executeUpdate:@"drop trigger fail_seed"]); }];
        download(seed);
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
        XCTAssertEqual(chain.getBlockCount, 1);

        // Recover if the process exited between the SQLite commit and the preference write.
        [defaults setDownloadSpvFinish:NO];
        chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        [util syncSpvBlock];
        [self waitForStoredWalletRead:util];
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

- (void)waitForStoredWalletRead:(BlockUtil *)blocks {
    if (![blocks valueForKey:@"spvRequest"]) return;
    XCTestExpectation *finished = [self keyValueObservingExpectationForObject:blocks keyPath:@"spvRequest" expectedValue:nil];
    [self waitForExpectations:@[finished] timeout:3];
}

- (void)waitForRestoreProof:(PeerRestartRecorder *)recorder {
    if (recorder.verify) return;
    XCTestExpectation *proof = [self keyValueObservingExpectationForObject:recorder keyPath:@"verify"
            handler:^BOOL(id object, NSDictionary *change) { return recorder.verify != nil; }];
    [self waitForExpectations:@[proof] timeout:3];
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
    TestSPVApi *api = [TestSPVApi new];
    __block NSUInteger calls = 0;
    api.fetch = ^(NSString *url, void (^reply)(id)) {
        calls++;
        [[BTSettings instance] setAppMode:COLD];
        reply(@979777);
    };
    @try {
        __block BOOL finished = NO;
        [api getSpvBlockFromSource:SPVBlockSourceMempool height:0 completion:^(NSDictionary *dict) {
            XCTAssertNil(dict);
            finished = YES;
        }];
        XCTAssertTrue(finished);
        XCTAssertEqual(calls, 1u);
    } @finally {
        [[BTSettings instance] setAppMode:mode];
        if (mode == NoChoose) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"app_mode"];
    }
}

- (void)testLateHostTipDoesNotConsumeWalletTestResponses {
    // Hold the host's height response until the test starts using its own checkpoint source.
    AppMode mode = [BTSettings instance].getAppMode;
    __block void (^pendingTip)(id);
    __block NSUInteger hostRequests = 0;
    Method fetch = class_getInstanceMethod(BitherApi.class, @selector(getSPVJSON:completion:));
    IMP host = imp_implementationWithBlock(^(id receiver, NSString *url, void (^reply)(id)) {
        if (++hostRequests == 1) pendingTip = reply;
        else reply(nil);
    });
    IMP original = method_setImplementation(fetch, host);
    @try {
        if (mode == COLD) [[BTSettings instance] setAppMode:HOT];
        [[BitherApi instance] getSpvBlockFromSource:SPVBlockSourceMempool height:0 completion:^(NSDictionary *dict) {}];
        XCTAssertNotNil(pendingTip);
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            if (pendingTip) pendingTip(@(self.sampleBoundary.blockNo + 5));
            XCTAssertEqual(hostRequests, 2u);
            XCTAssertEqual(self.requests.count, 0u);
        }];
    } @finally {
        method_setImplementation(fetch, original);
        imp_removeBlock(host);
        if (mode == COLD) [[BTSettings instance] setAppMode:COLD];
    }
}

- (void)testManualResetResumesAfterCheckpointCommitWithoutDelegate {
    self.readingStoredWallet = YES;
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
                [self waitForStoredWalletRead:util];
                XCTAssertTrue(util.syncSpvFinish);
                XCTAssertEqual(chain.getBlockCount, 1);
                XCTAssertEqualObjects(chain.lastBlock.blockHash, self.sampleBoundary.blockHash);
            }
            [peers clearPeerAndRestart];
            XCTAssertEqualObjects(recorder.events, (@[@"clear", @"resume", @"clear", @"resume", @"clear", @"start"]));
        }];
    } @finally {
        [NSNotificationCenter.defaultCenter removeObserver:peers name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
        [self retireTestWallet:util recorder:recorder];
        method_setImplementation(resume, oldResume);
        method_setImplementation(peer, oldPeer);
        method_setImplementation(blocks, oldBlocks);
        imp_removeBlock(stub);
        imp_removeBlock(wallet);
        if (mode == NoChoose) [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"app_mode"];
        else [[BTSettings instance] setAppMode:mode];
    }
}

- (BTBlock *)blockAfterSampleBoundary {
    BTBlock *block = [BTBlock blockWithMessage:(@"00c018202483cb1791d39852419134a112740c0c798d20ef67c000000000000000000000"
                                                @"ff485d02f0ee946ab948aea67e0d1942867f5ee01457c8bd8712b3ac6d92e1c46ff51c6b09170217a8e28a03").hexToData];
    block.isMain = YES;
    block.blockNo = self.sampleBoundary.blockNo + 1;
    return block;
}

- (void)testAddressHistoryKeepsConfirmedBlocksUntilPeersHaveStopped {
    [self checkAddressHistory:HistoryConnected];
}

- (void)testHistoryStartedWhileConnectedCannotRollBackAfterWifiPause {
    [self checkAddressHistory:HistoryPaused];
}

- (void)testHDHistoryAfterPausedAddressSyncKeepsTheNewConfirmation {
    [self checkAddressHistory:HistoryPausedWithHD];
}

- (void)testHistoryCannotRollBackWhilePeerWriteAndStopAreQueued {
    [self checkAddressHistory:HistoryPendingWrite];
}

- (void)testHistoryCannotRollBackNewTipAfterPeerQueueDrains {
    [self checkAddressHistory:HistoryAdvancedTip];
}

- (void)testManualReloadKeepsPeersStoppedThroughRetry {
    [self checkReloadRetryDuringDismissal:NO leaveSettings:NO];
}

- (void)testManualReloadRetriesAfterUnlockDismissal {
    [self checkReloadRetryDuringDismissal:YES leaveSettings:NO];
}

- (void)testManualReloadReleasesRestartIfSettingsCloseDuringUnlock {
    [self checkReloadRetryDuringDismissal:YES leaveSettings:YES];
}

- (void)checkReloadRetryDuringDismissal:(BOOL)unlocking leaveSettings:(BOOL)leaveSettings {
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:ApplicationDelegate.window.windowScene];
    UIViewController *controller = [UIViewController new];
    window.rootViewController = controller;
    window.hidden = NO;
    TestReloadSetting *setting = [TestReloadSetting new];
    setting.controller = controller;
    ReloadTestPeers *peers = [ReloadTestPeers new];
    BTPeerManager *manager = [walletClass(BTPeerManager.class) instance];
    BTAddressManager *wallet = [walletClass(BTAddressManager.class) instance];
    VoidBlock failReload = ^{
        @autoreleasepool {
            __block VoidBlock restart;
            [self withHotPeers:^(PeerUtil *unused, PeerRestartRecorder *recorder) {
                restart = [peers stopPeerForTransactionReload];
                [peers stopPeerAfterBackgroundFetch];
                [peers resumeAfterBackgroundFetch];
                [peers startPeer];
                [peers networkChanged:ReachableViaWiFi];
                [peers clearPeerAndRestart];
                XCTAssertTrue(peers.explicitlyStopped);
                XCTAssertEqualObjects(recorder.events, (@[@"stop", @"stop"]));
                XCTAssertNil([peers stopPeerForTransactionReload]);
            }];
            DialogProgress *progress = [[DialogProgress alloc] initWithMessage:@"Reload"];
            [setting syncWallet:progress restartPeers:restart];
        }
    };
    @try {
        if (unlocking) {
            UIViewController *pin = [UIViewController new];
            pin.modalPresentationStyle = UIModalPresentationFullScreen;
            XCTestExpectation *presented = [self expectationWithDescription:@"PIN presented"];
            [controller presentViewController:pin animated:NO completion:^{ [presented fulfill]; }];
            [self waitForExpectations:@[presented] timeout:3];
            XCTestExpectation *dismissed = [self expectationWithDescription:@"PIN dismissed"];
            [pin dismissViewControllerAnimated:YES completion:^{
                dispatch_async(dispatch_get_main_queue(), ^{ [dismissed fulfill]; });
            }];
            [pin.transitionCoordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                XCTAssertTrue(pin.isBeingDismissed);
                XCTAssertEqual(controller.view.window, window);
                failReload();
                XCTAssertEqual(pin.childViewControllers.count, 0u);
                if (leaveSettings) setting.controller = nil;
            } completion:nil];
            [self waitForExpectations:@[dismissed] timeout:3];
        } else {
            failReload();
        }

        XCTAssertEqual(setting.attempts, 1u);
        [peers startPeer];
        if (leaveSettings) {
            XCTAssertEqual(controller.childViewControllers.count, 0u);
            XCTAssertEqual(peers.starts, 1u);
            return;
        }
        XCTAssertTrue(peers.explicitlyStopped);
        XCTAssertEqual(peers.starts, 0u);
        XCTAssertEqual(controller.childViewControllers.count, 1u);
        UIView *alert = controller.childViewControllers.lastObject.view.subviews.lastObject;
        XCTAssertTrue([alert isKindOfClass:DialogAlert.class]);
        XCTAssertEqual(alert.window, window);
        if (!alert) return;
        peers.started = [self expectationWithDescription:@"one restart after retry"];
        for (UIView *view in alert.subviews) {
            if ([view isKindOfClass:UIButton.class]) [(UIButton *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
        XCTestExpectation *host = [self expectationWithDescription:@"host peer callback during retry"];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            XCTAssertEqual([walletClass(BTPeerManager.class) instance], manager);
            XCTAssertEqual([walletClass(BTAddressManager.class) instance], wallet);
            [host fulfill];
        });
        [self waitForExpectations:@[host, peers.started] timeout:3];
        XCTAssertEqual(setting.attempts, 2u);
        XCTAssertFalse(peers.explicitlyStopped);
        XCTAssertEqual(peers.starts, 1u);
    } @finally {
        window.hidden = YES;
        window.rootViewController = nil;
    }
}

- (void)testManualReloadIgnoresLateFailureDuringRetry {
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:ApplicationDelegate.window.windowScene];
    UIViewController *controller = [UIViewController new];
    window.rootViewController = controller;
    window.hidden = NO;
    TestReloadSetting *setting = [TestReloadSetting new];
    setting.controller = controller;
    ReloadTestPeers *peers = [ReloadTestPeers new];
    NSError *timeout = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    XCTestExpectation *retried = [self expectationWithDescription:@"retry in progress"];
    __block ErrorHandler firstFailure;
    __block VoidBlock finishRetry;
    __block DialogProgress *active;
    setting.request = ^(DialogProgress *progress, VoidBlock done, ErrorHandler fail) {
        if (!firstFailure) {
            firstFailure = fail;
            fail(timeout);
        } else {
            active = progress;
            finishRetry = done;
            [retried fulfill];
        }
    };
    @try {
        __block VoidBlock restart;
        [self withHotPeers:^(PeerUtil *unused, PeerRestartRecorder *recorder) {
            restart = [peers stopPeerForTransactionReload];
        }];
        DialogProgress *first = [[DialogProgress alloc] initWithMessage:@"Reload"];
        XCTestExpectation *shown = [self expectationWithDescription:@"first reload visible"];
        [first showInWindow:window completion:^{ [shown fulfill]; }];
        [self waitForExpectations:@[shown] timeout:3];
        [setting syncWallet:first restartPeers:restart];
        NSPredicate *hidden = [NSPredicate predicateWithFormat:@"shown == NO"];
        [self waitForExpectations:@[[self expectationForPredicate:hidden evaluatedWithObject:first handler:nil]] timeout:3];
        UIView *alert = controller.childViewControllers.lastObject.view.subviews.lastObject;
        XCTAssertTrue([alert isKindOfClass:DialogAlert.class]);
        for (UIView *view in alert.subviews) {
            if ([view isKindOfClass:UIButton.class]) [(UIButton *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
        [self waitForExpectations:@[retried] timeout:3];
        XCTAssertEqual(setting.attempts, 2u);
        XCTAssertNotNil(firstFailure);
        XCTAssertNotNil(finishRetry);
        if (!firstFailure || !finishRetry) return;
        XCTAssertEqual(active.window, window);
        XCTAssertEqual(active.alpha, 1);

        // The previous HD fallback fails after the user has already retried.
        firstFailure(timeout);
        XCTAssertTrue(active.shown);
        XCTAssertEqual(active.window, window);
        XCTAssertEqual(active.alpha, 1);
        XCTAssertEqual(controller.childViewControllers.count, 1u);
        XCTAssertTrue(peers.explicitlyStopped);
        XCTAssertEqual(peers.starts, 0u);

        finishRetry();
        [self waitForExpectations:@[[self expectationForPredicate:hidden evaluatedWithObject:active handler:nil]] timeout:3];
        XCTAssertEqual(controller.childViewControllers.count, 0u);
        XCTAssertFalse(peers.explicitlyStopped);
        XCTAssertEqual(peers.starts, 1u);
    } @finally {
        setting.request = nil;
        firstFailure = nil;
        finishRetry = nil;
        window.hidden = YES;
        window.rootViewController = nil;
    }
}

- (void)testManualReloadRestartsWhenHDFallbackSucceedsUnderPIN {
    [self checkHDFallbackWithPINVisible:YES beforeReply:nil];
}

- (void)testManualReloadRestartsAfterHDFallbackSucceedsFollowingPIN {
    [self checkHDFallbackWithPINVisible:NO beforeReply:nil];
}

- (void)testManualReloadHDFallbackRespectsLaterStop {
    [self checkHDFallbackWithPINVisible:NO beforeReply:^(ReloadTestPeers *peers) { [peers stopPeer]; }];
}

- (void)testManualReloadHDFallbackDoesNotRepeatForegroundRestart {
    [self checkHDFallbackWithPINVisible:NO beforeReply:^(ReloadTestPeers *peers) {
        [peers startPeer];
        XCTAssertEqual(peers.starts, 1u);
    }];
}

- (void)testManualReloadHDFallbackCannotFinishNewerReload {
    __block VoidBlock restart;
    __block ReloadTestPeers *current;
    [self checkHDFallbackWithPINVisible:NO beforeReply:^(ReloadTestPeers *peers) {
        current = peers;
        restart = [peers stopPeerForTransactionReload];
        XCTAssertNotNil(restart);
    }];
    if (restart) restart();
    XCTAssertEqual(current.starts, 1u);
}

- (void)checkHDFallbackWithPINVisible:(BOOL)pinVisible beforeReply:(void (^)(ReloadTestPeers *))beforeReply {
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:ApplicationDelegate.window.windowScene];
    UIViewController *controller = [UIViewController new];
    window.rootViewController = controller;
    window.hidden = NO;
    ReloadTxSetting *setting = [ReloadTxSetting new];
    setting.controller = controller;
    DialogProgress *progress = [[DialogProgress alloc] initWithMessage:@"Reload"];
    ReloadTestPeers *peers = [ReloadTestPeers new];
    HistoryTestHDAccount *account = [HistoryTestHDAccount new];
    __block DictResponseBlock reply;
    // Reopen the same database so the host's singletons are restored during UIKit transitions.
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    self.walletDatabasePath = path;
    [self addTeardownBlock:^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; }];
    @try {
        XCTestExpectation *shown = [self expectationWithDescription:@"reload visible"];
        [progress showInWindow:window completion:^{ [shown fulfill]; }];
        [self waitForExpectations:@[shown] timeout:3];
        UIViewController *pin = [UIViewController new];
        pin.modalPresentationStyle = UIModalPresentationFullScreen;
        XCTestExpectation *covered = [self expectationWithDescription:@"PIN covers settings"];
        [controller presentViewController:pin animated:NO completion:^{ [covered fulfill]; }];
        [self waitForExpectations:@[covered] timeout:3];
        XCTAssertNil(controller.viewIfLoaded.window);

        @autoreleasepool {
            [self withHotPeers:^(PeerUtil *unused, PeerRestartRecorder *recorder) {
                recorder.hdAccountMonitored = account;
                [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
                    [queue inDatabase:^(FMDatabase *db) {
                        XCTAssertTrue([db executeUpdate:[[walletClass(BTDatabaseManager.class) instance] valueForKey:@"hdAccountAddressSql"]]);
                        XCTAssertTrue([db executeUpdate:@"insert into hd_account_addresses "
                                       "(hd_account_id,path_type,address_index,is_issued,address,pub,is_synced) "
                                       "values (1,0,0,0,'hd-address','pub',0)"]);
                    }];
                    reply = [self startHDReloadWithTimeout:setting progress:progress peers:peers];
                }];
            }];
        }
        XCTAssertNotNil(reply);
        if (!reply) return;
        XCTestExpectation *hidden = [self expectationForPredicate:[NSPredicate predicateWithFormat:@"shown == NO"] evaluatedWithObject:progress handler:nil];
        [self waitForExpectations:@[hidden] timeout:3];
        XCTAssertEqual(pin.childViewControllers.count, 0u);
        if (!pinVisible) {
            XCTestExpectation *unlocked = [self expectationWithDescription:@"settings visible again"];
            [pin dismissViewControllerAnimated:NO completion:^{ [unlocked fulfill]; }];
            [self waitForExpectations:@[unlocked] timeout:3];
            XCTAssertEqual(controller.viewIfLoaded.window, window);
        } else {
            XCTAssertNil(controller.viewIfLoaded.window);
        }
        XCTAssertEqual(controller.childViewControllers.count, 0u);
        XCTAssertTrue(peers.explicitlyStopped);
        XCTAssertEqual(peers.starts, 0u);

        [self withHotPeers:^(PeerUtil *unused, PeerRestartRecorder *recorder) {
            recorder.hdAccountMonitored = account;
            if (beforeReply) beforeReply(peers);
            NSUInteger starts = peers.starts;
            BOOL stopped = peers.explicitlyStopped;
            [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
                __block NSUInteger completions = 0;
                id observer = [NSNotificationCenter.defaultCenter addObserverForName:BTAddressTxLoadingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
                    if (!note.object) completions++;
                }];
                @try {
                    reply(@{@"err_code": @200, @"data": @{@"address": @"hd-address", @"balance": @0, @"tx_count": @0}});
                } @finally {
                    [NSNotificationCenter.defaultCenter removeObserver:observer];
                }
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertEqual([db intForQuery:@"select is_synced from hd_account_addresses where address='hd-address'"], 1);
                }];
                XCTAssertEqual(completions, beforeReply ? 0u : 1u);
                XCTAssertEqual(peers.starts, starts + (beforeReply ? 0u : 1u));
                XCTAssertEqual(peers.explicitlyStopped, beforeReply ? stopped : NO);
            }];
        }];
    } @finally {
        [controller dismissViewControllerAnimated:NO completion:nil];
        window.hidden = YES;
        window.rootViewController = nil;
    }
}

// Fail the primary lookup, then let the test deliver the real HD fallback callback after dismissal.
- (DictResponseBlock)startHDReloadWithTimeout:(ReloadTxSetting *)setting progress:(DialogProgress *)progress peers:(ReloadTestPeers *)peers {
    __block DictResponseBlock reply;
    Method util = class_getClassMethod(PeerUtil.class, @selector(instance));
    Method primary = class_getInstanceMethod(BlockchairQueryAddressUnspentApi.class, @selector(queryAddressUnspent:callback:andErrorCallBack:));
    Method backup = class_getInstanceMethod(BitherApi.class, @selector(queryAddress:callback:andErrorCallBack:));
    IMP getPeers = imp_implementationWithBlock(^id(id receiver) { return peers; });
    IMP timeout = imp_implementationWithBlock(^(id receiver, NSString *addr, DictResponseBlock done, ErrorHandler fail) {
        [peers startPeer]; // Foreground startup must still wait for this reload.
        XCTAssertEqual(peers.starts, 0u);
        fail([NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
    });
    IMP delayed = imp_implementationWithBlock(^(id receiver, NSString *addr, DictResponseBlock done, ErrorHandler fail) {
        XCTAssertEqualObjects(addr, @"hd-address");
        reply = done;
    });
    IMP oldUtil = method_setImplementation(util, getPeers);
    IMP oldPrimary = method_setImplementation(primary, timeout);
    IMP oldBackup = method_setImplementation(backup, delayed);
    @try {
        [setting syncWallet:progress restartPeers:[peers stopPeerForTransactionReload]];
    } @finally {
        method_setImplementation(backup, oldBackup);
        method_setImplementation(primary, oldPrimary);
        method_setImplementation(util, oldUtil);
        imp_removeBlock(delayed);
        imp_removeBlock(timeout);
        imp_removeBlock(getPeers);
    }
    return reply;
}

- (void)testManualReloadReleasesRestartAfterTransactionDetailsPageFails {
    [self checkReloadPageFailureWithFallback:NO];
}

- (void)testManualReloadReleasesRestartAfterFallbackPageFails {
    [self checkReloadPageFailureWithFallback:YES];
}

- (void)checkReloadPageFailureWithFallback:(BOOL)fallback {
    [self withHotPeers:^(PeerUtil *unused, PeerRestartRecorder *recorder) {
        ReloadTestPeers *peers = [ReloadTestPeers new];
        HistoryTestAddress *address = [HistoryTestAddress new];
        address.isSyncComplete = NO;
        recorder.allAddresses = @[address];
        NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
        // Exercise the real paging callbacks, including the reference to the next page.
        Method list = class_getInstanceMethod(BlockchairQueryAddressUnspentApi.class, @selector(queryAddressUnspent:callback:andErrorCallBack:));
        Method details = class_getInstanceMethod(BlockchairUnspentTxsApi.class, @selector(queryUnspentTxs:callback:andErrorCallBack:));
        Method backup = class_getInstanceMethod(BitherApi.class, @selector(queryAddressUnspent:withPage:callback:andErrorCallBack:));
        __block NSUInteger detailPages = 0, backupPages = 0;
        IMP getList = imp_implementationWithBlock(^(id receiver, NSString *addr, DictResponseBlock done, ErrorHandler fail) {
            if (fallback) fail(offline);
            else done(@{BLOCKCHAIR_UTXO: @[@{@"address": addr, @"transaction_hash": @"tx1"},
                                           @{@"address": addr, @"transaction_hash": @"tx2"}]});
        });
        IMP getDetails = imp_implementationWithBlock(^(id receiver, NSString *hash, DictResponseBlock done, ErrorHandler fail) {
            if (++detailPages == 1) done(@{});
            else fail(offline);
        });
        IMP getBackup = imp_implementationWithBlock(^(id receiver, NSString *addr, int page, DictResponseBlock done, ErrorHandler fail) {
            backupPages++;
            XCTAssertEqual(page, (int)backupPages);
            if (backupPages == 1) done(@{@"err_code": @200, @"data": @{@"list": @[], @"pagesize": @1, @"total_count": @2}});
            else fail(offline);
        });
        IMP oldList = method_setImplementation(list, getList);
        IMP oldDetails = method_setImplementation(details, getDetails);
        IMP oldBackup = method_setImplementation(backup, getBackup);
        @try {
            @autoreleasepool {
                // A covered settings page has no window to host a retry.
                DialogProgress *progress = [[DialogProgress alloc] initWithMessage:@"Reload"];
                [[ReloadTxSetting new] syncWallet:progress restartPeers:[peers stopPeerForTransactionReload]];
            }
        } @finally {
            method_setImplementation(backup, oldBackup);
            method_setImplementation(details, oldDetails);
            method_setImplementation(list, oldList);
            imp_removeBlock(getBackup);
            imp_removeBlock(getDetails);
            imp_removeBlock(getList);
        }
        XCTAssertEqual(detailPages, fallback ? 0u : 2u);
        XCTAssertEqual(backupPages, fallback ? 2u : 0u);
        XCTAssertFalse([TransactionsUtil getIsReloading]);
        XCTAssertTrue(peers.explicitlyStopped);
        [peers startPeer];
        XCTAssertEqual(peers.starts, 1u);
        [peers clearPeerAndRestart];
        XCTAssertTrue([recorder.events containsObject:@"clear"]);
        XCTAssertNotNil([peers stopPeerForTransactionReload]);
    }];
}

- (void)testAbandonedManualReloadAllowsLaterRestart {
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        @autoreleasepool {
            XCTAssertNotNil([peers stopPeerForTransactionReload]);
        }
        XCTAssertTrue(peers.explicitlyStopped);
        [peers clearPeerAndRestart];
        XCTAssertEqualObjects(recorder.events, (@[@"stop", @"clear", @"start"]));
    }];
}

- (void)testReloadWaitsForStopCleanupBeforeClearingAndRescanning {
    [self checkAddressHistory:HistoryManualReload];
}

- (void)reloadWithPendingStop:(PeerRestartRecorder *)recorder queue:(FMDatabaseQueue *)queue {
    HistoryTestAddress *address = [HistoryTestAddress new];
    address.isSyncComplete = YES;
    recorder.allAddresses = @[address];
    BTPeerManager *manager = [walletClass(BTPeerManager.class) instance];
    manager.running = YES;
    NSOperationQueue *operations = [manager valueForKey:@"q"];
    operations.suspended = YES;
    // Inspect the wallet when reload registers its continuation, then let the real stop finish.
    Method after = class_getInstanceMethod(manager.class, @selector(afterPendingPeerTasks:));
    IMP originalAfter = method_getImplementation(after);
    XCTestExpectation *waiting = [self expectationWithDescription:@"reload waits for stop"];
    IMP observe = imp_implementationWithBlock(^(id receiver, dispatch_block_t resume) {
        ((void (*)(id, SEL, dispatch_block_t))originalAfter)(receiver, @selector(afterPendingPeerTasks:), resume);
        if (receiver == manager) [waiting fulfill];
    });
    method_setImplementation(after, observe);
    // Run the actual reset, history request and rollback, stopping just before reconnection.
    XCTestExpectation *finished = [self expectationWithDescription:@"manual reload completed"];
    Method start = class_getInstanceMethod(PeerUtil.class, @selector(continuePeerStartup));
    __block NSUInteger starts = 0;
    IMP stub = imp_implementationWithBlock(^(id receiver) {
        starts++;
        if (address.imported) [finished fulfill];
    });
    IMP original = method_setImplementation(start, stub);
    @try {
        [[ReloadTxSetting new] reloadTx:nil];
        [self waitForExpectations:@[waiting] timeout:3];
        PeerUtil *peers = [PeerUtil instance];
        [peers startPeer]; // Foreground and background fetch both request startup here.
        XCTAssertTrue(peers.explicitlyStopped);
        XCTAssertEqual(starts, 0u);
        XCTAssertFalse(manager.running);
        XCTAssertGreaterThan(manager.waitingTaskCount, 0);
        XCTAssertTrue(address.isSyncComplete);
        [queue inDatabase:^(FMDatabase *db) { XCTAssertEqual([db intForQuery:@"select count(*) from txs"], 1); }];
        operations.suspended = NO;
        [self waitForExpectations:@[finished] timeout:3];
        XCTAssertEqual(starts, 1u);
        XCTAssertFalse(peers.explicitlyStopped);
        XCTAssertEqual(address.imported, 1u);
        XCTAssertTrue(address.isSyncComplete);
        XCTAssertEqual(manager.waitingTaskCount, 0);
    } @finally {
        operations.suspended = NO;
        method_setImplementation(start, original);
        imp_removeBlock(stub);
        method_setImplementation(after, originalAfter);
        imp_removeBlock(observe);
    }
}

- (void)deliverHistory:(VoidBlock)reply afterPeerWrite:(BOOL)afterWrite {
    BTPeerManager *manager = [walletClass(BTPeerManager.class) instance];
    BTBlockChain *chain = manager.blockChain;
    BTBlock *tip = chain.lastBlock;
    BTBlock *next = self.secondAfterEarlierBoundary;
    NSOperationQueue *operations = [manager valueForKey:@"q"];
    operations.suspended = YES;
    @try {
        // The request started while idle. A peer then queued a write and stopped.
        manager.running = YES;
        [operations addOperationWithBlock:^{
            XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 1);
        }];
        [manager stop];
        XCTAssertFalse(manager.running);
        XCTAssertGreaterThan(manager.waitingTaskCount, 0);
        if (!afterWrite) {
            reply();
            XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
        }
        XCTestExpectation *drained = [self expectationWithDescription:@"write and stop completed"];
        [manager afterPendingPeerTasks:^{ [drained fulfill]; }];
        operations.suspended = NO;
        [self waitForExpectations:@[drained] timeout:3];
        XCTAssertEqual(manager.waitingTaskCount, 0);
        if (afterWrite) {
            XCTAssertFalse(manager.running);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, next.blockHash);
            reply();
        }
        XCTAssertEqualObjects(chain.lastBlock.blockHash, next.blockHash);
    } @finally {
        operations.suspended = NO;
    }
}

- (void)checkAddressHistory:(HistoryScenario)scenario {
    BOOL includeHD = scenario == HistoryPausedWithHD;
    BOOL pause = scenario == HistoryPaused || includeHD;
    BOOL manual = scenario == HistoryManualReload;
    BOOL peerWrite = scenario == HistoryPendingWrite || scenario == HistoryAdvancedTip;
    BOOL usePeerQueue = manual || peerWrite;
    self.readingStoredWallet = usePeerQueue;
    if (manual) {
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        self.walletDatabasePath = path;
        [self addTeardownBlock:^{ [NSFileManager.defaultManager removeItemAtPath:path error:nil]; }];
    }
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        recorder.running = recorder.connected = YES;
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            // Reopen a pre-upgrade wallet with a confirmation newer than the address's last UTXO.
            BTBlock *seed = peerWrite ? self.earlierBoundary : self.sampleBoundary;
            seed.isMain = YES;
            BTBlock *tip = peerWrite ? self.firstAfterEarlierBoundary : self.blockAfterSampleBoundary;
            [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
            BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
            if (usePeerQueue) {
                // Peer startup reads inputs and outputs. clearAllTx drops the transaction and peer tables.
                BTDatabaseManager *schema = [walletClass(BTDatabaseManager.class) instance];
                [queue inDatabase:^(FMDatabase *db) {
                    for (NSString *key in @[@"insSql", @"outsSql", @"addressesTxsSql", @"peersSql", @"hdAccountAddressSql"]) {
                        XCTAssertTrue([db executeUpdate:[schema valueForKey:key]]);
                    }
                }];
            }
            HistoryTestHDAccount *account = nil;
            if (includeHD) {
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue([db executeUpdate:[[walletClass(BTDatabaseManager.class) instance] valueForKey:@"hdAccountAddressSql"]]);
                    XCTAssertTrue([db executeUpdate:@"insert into hd_account_addresses "
                                   "(hd_account_id,path_type,address_index,is_issued,address,pub,is_synced) "
                                   "values (1,0,0,0,'hd-address','pub',0)"]);
                }];
                account = [HistoryTestHDAccount new];
                recorder.hdAccountMonitored = account;
            }
            VoidBlock confirm = ^{
                XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[tip]], 1);
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values('existing',?)", @(tip.blockNo)]));
                }];
            };
            if (!pause) confirm();
            Method blocks = class_getClassMethod(walletClass(BTBlockChain.class), @selector(instance));
            Method list = class_getInstanceMethod(BlockchairQueryAddressUnspentApi.class, @selector(queryAddressUnspent:callback:andErrorCallBack:));
            Method details = class_getInstanceMethod(BlockchairUnspentTxsApi.class, @selector(queryUnspentTxs:callback:andErrorCallBack:));
            IMP getChain = imp_implementationWithBlock(^id(id receiver) { return chain; });
            __block VoidBlock beforeReply = nil;
            IMP getList = imp_implementationWithBlock(^(id receiver, NSString *address, DictResponseBlock done, ErrorHandler fail) {
                if (pause && recorder.running) {
                    confirm();
                    [peers networkChanged:ReachableViaWWAN];
                    XCTAssertFalse(recorder.running);
                    XCTAssertEqual(recorder.waitingTaskCount, 0);
                }
                if (beforeReply) beforeReply();
                VoidBlock reply = ^{
                    done(@{BLOCKCHAIR_HAS_UTXO_ADDRESSES: address,
                           BLOCKCHAIR_UTXO: @[@{@"address": address, @"transaction_hash": [NSString hexWithData:seed.blockHash]}]});
                };
                if (peerWrite) [self deliverHistory:reply afterPeerWrite:scenario == HistoryAdvancedTip];
                else reply();
            });
            IMP getDetails = imp_implementationWithBlock(^(id receiver, NSString *hash, DictResponseBlock done, ErrorHandler fail) {
                done(@{hash: @{@"transaction": @{@"block_id": @(seed.blockNo), @"hash": hash, @"time": @"2026-12-01 01:00:00"}}});
            });
            IMP oldChain = method_setImplementation(blocks, getChain);
            IMP oldList = method_setImplementation(list, getList);
            IMP oldDetails = method_setImplementation(details, getDetails);
            Method peer = class_getClassMethod(walletClass(BTPeerManager.class), @selector(instance));
            IMP oldPeer = NULL, getPeer = NULL;
            @try {
                if (usePeerQueue) {
                    recorder.checkpointSourcesUnavailable = YES; // Keep the host's viewWillAppear: from calling startPeer.
                    BTPeerManager *manager = [walletClass(BTPeerManager.class) new];
                    getPeer = imp_implementationWithBlock(^id(id receiver) { return manager; });
                    oldPeer = method_setImplementation(peer, getPeer);
                }
                if (manual) {
                    beforeReply = ^{
                        [peers startPeer];
                        XCTAssertTrue(peers.explicitlyStopped);
                    };
                    [self reloadWithPendingStop:recorder queue:queue];
                    XCTAssertEqual(chain.getBlockCount, 1);
                    XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
                    XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[self.blockAfterSampleBoundary]], 1);
                    XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
                    FMDatabase *reader = [FMDatabase databaseWithPath:queue.path];
                    XCTAssertTrue([reader open]);
                    XCTAssertEqual([reader intForQuery:@"select count(*) from txs where tx_hash='existing'"], 0);
                    XCTAssertEqual([reader intForQuery:@"select max(block_no) from blocks where is_main=1"], tip.blockNo);
                    [reader close];
                    return;
                }
                VoidBlock sync = ^{
                    HistoryTestAddress *address = [HistoryTestAddress new];
                    recorder.allAddresses = @[address];
                    __block NSUInteger completions = 0;
                    [TransactionsUtil syncWallet:^{ completions++; } andErrorCallBack:^(NSError *error) {
                        XCTFail(@"%@", error);
                    } addressTxLoading:^(NSString *name) {}];
                    XCTAssertEqual(completions, 1u);
                    XCTAssertEqual(address.imported, 1u);
                    XCTAssertEqual(address.saves, 1u);
                    XCTAssertTrue(address.isSyncComplete);
                    XCTAssertFalse(TransactionsUtil.getIsReloading);
                };
                sync();
                if (peerWrite) {
                    XCTAssertEqual(chain.getBlockCount, 3);
                    [queue inDatabase:^(FMDatabase *db) {
                        XCTAssertEqual([db intForQuery:@"select block_no from txs where tx_hash='existing'"], tip.blockNo);
                    }];
                    return;
                }
                if (includeHD) XCTAssertEqual(account.imported, 1u);
                XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
                if (pause) {
                    XCTAssertEqualObjects(recorder.events, @[@"stop"]);
                } else {
                    XCTAssertEqual(recorder.events.count, 0u);
                    recorder.connected = NO; // Reconnecting.
                    sync();
                    XCTAssertEqual(chain.getBlockCount, 2);
                    // Stopping before the response must not authorize a rollback, even at the same tip.
                    beforeReply = ^{ [peers networkChanged:ReachableViaWWAN]; };
                    sync();
                    XCTAssertFalse(recorder.running);
                    XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
                    beforeReply = nil;
                }
                recorder.running = NO;
                recorder.waitingTaskCount = 1; // stop has returned, a peer write is still finishing.
                sync();
                XCTAssertEqual(chain.getBlockCount, 2);
                if (!pause) {
                    // The request began with pending writes, even though the response arrives after cleanup.
                    beforeReply = ^{ recorder.waitingTaskCount = 0; };
                    sync();
                    beforeReply = nil;
                    XCTAssertEqualObjects(chain.lastBlock.blockHash, tip.blockHash);
                }
                [queue inDatabase:^(FMDatabase *db) {
                    FMResultSet *row = [db executeQuery:@"select block_no from txs where tx_hash='existing'"];
                    XCTAssertTrue([row next]);
                    XCTAssertEqual([row intForColumnIndex:0], tip.blockNo);
                    [row close];
                }];

                recorder.waitingTaskCount = 0; // Manual reload with peers fully stopped.
                sync();
                XCTAssertEqual(chain.getBlockCount, 1);
                XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
            } @finally {
                if (oldPeer) {
                    method_setImplementation(peer, oldPeer);
                    imp_removeBlock(getPeer);
                }
                method_setImplementation(details, oldDetails);
                method_setImplementation(list, oldList);
                method_setImplementation(blocks, oldChain);
                imp_removeBlock(getDetails);
                imp_removeBlock(getList);
                imp_removeBlock(getChain);
            }
        }];
    }];
}

- (void)testLegacyWalletReusesItsSQLiteBoundaryWithoutAnAPIRequest {
    self.readingStoredWallet = YES;
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *seed = self.sampleBoundary;
        seed.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
        BTBlock *next = self.blockAfterSampleBoundary;
        [[walletClass(BTBlockProvider.class) instance] addBlock:next];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        XCTAssertNil(chain.spvCheckpoint);
        BlockUtil *util = [BlockUtil new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:YES];
        [util syncSpvBlock];
        [self waitForStoredWalletRead:util];
        XCTAssertEqualObjects(chain.spvCheckpoint.blockHash, seed.blockHash);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, next.blockHash);
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)withLegacyWalletMissingBoundary:(void (^)(BlockUtil *, PeerUtil *, PeerRestartRecorder *, UserDefaultsUtil *))test {
    self.readingStoredWallet = YES;
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            // A 2.1.5 backup can have a local tip and both flags, but no difficulty boundary.
            [[walletClass(BTBlockProvider.class) instance] addBlock:self.blockAfterSampleBoundary];
            [defaults setDownloadSpvFinish:YES];
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
            recorder.readStoredSyncFlag = YES;
            BlockUtil *blocks = [BlockUtil new];
            [blocks setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            Method instance = class_getClassMethod(BlockUtil.class, @selector(instance));
            IMP useWallet = imp_implementationWithBlock(^id(id receiver) { return blocks; });
            IMP original = method_setImplementation(instance, useWallet);
            @try {
                test(blocks, peers, recorder, defaults);
            } @finally {
                [peers stopPeer];
                [self retireTestWallet:blocks recorder:recorder];
                method_setImplementation(instance, original);
                imp_removeBlock(useWallet);
            }
        }];
    }];
}

- (void)testFirstForegroundResumesLegacyRestoreAfterBackgroundFetchTimeout {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        void (^late)(BOOL) = recorder.verify;
        recorder.verify = nil;
        [self finishFetchInState:UIApplicationStateBackground];
        XCTAssertTrue(peers.explicitlyStopped);
        [self.requests removeAllObjects];

        // The background launch had no scene. Let its stopped request finish before first foreground.
        UIViewController *launch = [[UIStoryboard storyboardWithName:@"MainStoryboard" bundle:nil] instantiateInitialViewController];
        [launch loadViewIfNeeded];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqualObjects(blocks.delegate, launch);
        XCTAssertEqual(self.requests.count, 0u);

        id<UISceneDelegate> scene = [NSClassFromString(@"BitherSceneDelegate") new];
        [scene sceneWillEnterForeground:UIApplication.sharedApplication.connectedScenes.anyObject];
        [self waitForRestoreProof:recorder];
        XCTAssertFalse(peers.explicitlyStopped);
        XCTAssertEqual(self.requests.count, 2u);
        if (late) late(YES);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
    }];
}

- (void)testFirstForegroundHonorsExplicitStopBeforeOrAfterFetchTimeout {
    for (NSNumber *first in @[@YES, @NO]) {
        [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
            blocks.delegate = self;
            if (first.boolValue) [peers stopPeer];
            [self finishFetchInState:UIApplicationStateBackground];
            if (!first.boolValue) [peers stopPeer];
            id<UISceneDelegate> scene = [NSClassFromString(@"BitherSceneDelegate") new];
            [scene sceneWillEnterForeground:UIApplication.sharedApplication.connectedScenes.anyObject];
            XCTAssertTrue(peers.explicitlyStopped);
            XCTAssertNil([blocks valueForKey:@"spvRequest"]);
            XCTAssertEqual(self.requests.count, 0u);
            XCTAssertFalse(recorder.running);
        }];
    }
}

- (void)testMissingTipKeepsTransactionSyncForExistingAddresses {
    for (NSNumber *empty in @[@NO, @YES]) {
        [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
            BTAddress *address = [BTAddress new];
            address.isSyncComplete = YES;
            recorder.allAddresses = @[address];
            [[[walletClass(BTDatabaseManager.class) instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
                if (empty.boolValue) XCTAssertTrue([db executeUpdate:@"delete from blocks"]);
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values('existing',?)",
                                @(self.sampleBoundary.blockNo - 10)]));
            }];
            if (!empty.boolValue) {
                BTBlock *seed = self.sampleBoundary;
                seed.isMain = YES;
                [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
            }
            // Simulate an unavailable initial tip read, or a backup containing only transactions.
            BTBlockChain *chain = [blocks valueForKey:@"blockChain"];
            [chain setValue:nil forKey:@"lastBlock"];
            blocks.delegate = self;
            self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
            XCTAssertTrue(blocks.syncSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertTrue(address.isSyncComplete);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, empty.boolValue ? self.sampleBoundary.blockHash : self.blockAfterSampleBoundary.blockHash);
            // Older Bitheri versions recover the existing tip in addSPVBlock: after the API lookup.
            BOOL canReload = [chain respondsToSelector:NSSelectorFromString(@"restoreMissingTipFromChain:")];
            XCTAssertEqual(self.requests.count, (empty.boolValue || !canReload) ? 2u : 0u);
        }];
    }
}

- (void)testLockedLegacyWalletRetriesOnceOffMainAndKeepsItsInitialization {
    [self checkLockedLegacyWalletWithMissingTip:YES];
}

- (void)testLockedCheckpointAfterTipLoadedRetriesOnceOffMainAndKeepsItsInitialization {
    [self checkLockedLegacyWalletWithMissingTip:NO];
}

- (void)testFailedBoundaryReadInOpenWalletRetriesLocallyOnWifi {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlock *seed = self.sampleBoundary;
        seed.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
        FMDatabaseQueue *queue = [[walletClass(BTDatabaseManager.class) instance] getTxDbQueue];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"alter table blocks rename to unavailable_blocks"]);
        }];
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
        XCTAssertTrue(defaults.getDownloadSpvFinish);

        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"alter table unavailable_blocks rename to blocks"]);
        }];
        XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [peers networkChanged:ReachableViaWiFi];
        [self waitForExpectations:@[started] timeout:3];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqual(self.requests.count, 0u);
    }];
}

- (void)checkLockedLegacyWalletWithMissingTip:(BOOL)missingTip {
    self.walletDatabasePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlock *seed = self.sampleBoundary;
        seed.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
        BTBlockChain *chain = [blocks valueForKey:@"blockChain"];
        if (missingTip) [chain setValue:nil forKey:@"lastBlock"];
        else XCTAssertNotNil(chain.lastBlock);
        XCTAssertNil(chain.spvCheckpoint);
        blocks.delegate = self;
        FMDatabaseQueue *queue = [[walletClass(BTDatabaseManager.class) instance] getTxDbQueue];
        FMDatabase *writer = [FMDatabase databaseWithPath:queue.path];
        __block LockedWalletReads reads = {0};
        XCTAssertTrue([writer open]);
        XCTAssertTrue([writer executeUpdate:@"begin exclusive"]);
        [queue inDatabase:^(FMDatabase *db) {
            sqlite3_busy_handler(db.sqliteHandle, recordLockedWalletRead, &reads);
        }];
        @try {
            [blocks syncSpvBlock];
            XCTAssertFalse(blocks.syncSpvFinish);
            [blocks syncSpvBlock];
            XCTAssertFalse(blocks.canOpenHotWallet);
            [self waitForStoredWalletRead:blocks];
            XCTAssertEqual(reads.attempts, 1u);
            XCTAssertFalse(reads.onMainThread);
            XCTAssertTrue(defaults.getDownloadSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertEqual(self.failures, 1u);
            XCTAssertEqual(self.requests.count, 0u);
        } @finally {
            [writer rollback];
            [writer close];
            [queue inDatabase:^(FMDatabase *db) { sqlite3_busy_handler(db.sqliteHandle, NULL, NULL); }];
        }

        recorder.currentReachabilityStatus = ReachableViaWWAN;
        if (!missingTip || [chain respondsToSelector:NSSelectorFromString(@"restoreMissingTipFromChain:")]) {
            // A database callback must be able to check readiness and request a retry
            // without synchronously entering its own FMDB queue again.
            XCTestExpectation *ready = [self keyValueObservingExpectationForObject:self keyPath:@"successes" expectedValue:@1];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertFalse(blocks.syncSpvFinish);
                    // Restricted networks allow viewing an initialized wallet with a readable tip.
                    XCTAssertEqual(blocks.canOpenHotWallet, !missingTip);
                    [blocks syncSpvBlock];
                }];
            });
            [self waitForExpectations:@[ready] timeout:3];
            XCTAssertTrue(blocks.syncSpvFinish);
            XCTAssertEqualObjects(chain.lastBlock.blockHash, self.blockAfterSampleBoundary.blockHash);
        }
        [blocks setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
        if (missingTip && ![chain respondsToSelector:NSSelectorFromString(@"restoreMissingTipFromChain:")]) {
            // Older pods can reload a missing tip only on the next launch.
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
        }
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqual(self.requests.count, 0u);
    }];
    [NSFileManager.defaultManager removeItemAtPath:self.walletDatabasePath error:nil];
}

- (void)testRereadLegacyTipAllowsViewingWhileProofWaitsForWifi {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [blocks valueForKey:@"blockChain"];
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        // Older pods have to load the wallet again on restart.
        if ([chain respondsToSelector:NSSelectorFromString(@"restoreMissingTipFromChain:")]) {
            [chain setValue:nil forKey:@"lastBlock"];
            blocks.delegate = self;
            [blocks syncSpvBlock];
            XCTAssertFalse(blocks.canOpenHotWallet);
            [self waitForStoredWalletRead:blocks];
            XCTAssertEqual(self.successes, 1u);
            blocks.delegate = nil;
        } else {
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
        }
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertNil(chain.spvCheckpoint);
        XCTAssertFalse(recorder.running);
        XCTAssertEqual(self.requests.count, 0u);

        recorder.currentReachabilityStatus = ReachableViaWiFi;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [peers networkChanged:ReachableViaWiFi];
        [self waitForRestoreProof:recorder];
        XCTAssertNotNil(recorder.verify);
        XCTAssertFalse(blocks.syncSpvFinish);
    }];
}

- (void)testWifiOnlyPreferenceStopsActiveProofWithoutReachabilityEvent {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [defaults setSyncBlockOnlyWifi:NO];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        void (^late)(BOOL) = recorder.verify;
        XCTAssertNotNil(late);
        recorder.verify = nil;

        [Setting getNetworkSetting].result(@{SETTING_VALUE: @YES});
        XCTAssertEqualObjects(recorder.events, (@[@"stop"]));
        XCTAssertNil([blocks valueForKey:@"spvRequest"]);
        if (late) late(YES);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertFalse(recorder.running);

        [self.requests removeAllObjects];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [peers networkChanged:ReachableViaWiFi];
        [self waitForRestoreProof:recorder];
        XCTAssertNotNil(recorder.verify);
        XCTAssertEqual(self.requests.count, 2u);
        [peers stopPeer];
        [Setting getNetworkSetting].result(@{SETTING_VALUE: @NO});
        XCTAssertTrue(peers.explicitlyStopped);
    }];
}

- (void)testLegacyWalletOpensAfterAllSourcesFailWithoutEnablingSyncOrSend {
    [self checkLegacyWalletOpensForViewingWithResponses:@[] rejectingProof:NO];
}

- (void)testLegacyWalletOpensForViewingWhenProofFailsAndOtherSourcesAreUnavailable {
    [self checkLegacyWalletOpensForViewingWithResponses:@[@(self.sampleBoundary.blockNo + 5),
            @[[self mempoolBlock:self.sampleBoundary]], NSNull.null, NSNull.null] rejectingProof:YES];
}

- (void)testLegacyWalletOpensForViewingWhenLastSourceProofFails {
    NSDictionary *m = [self mempoolBlock:self.sampleBoundary];
    NSDictionary *boundary = @{@"height": m[@"height"], @"hash": m[@"id"], @"ver": m[@"version"],
            @"prev_block": m[@"previousblockhash"], @"mrkl_root": m[@"merkle_root"], @"time": m[@"timestamp"],
            @"bits": m[@"bits"], @"nonce": m[@"nonce"]};
    [self checkLegacyWalletOpensForViewingWithResponses:@[NSNull.null, NSNull.null,
            @{@"height": @(self.sampleBoundary.blockNo + 5)}, @{@"blocks": @[boundary]}] rejectingProof:YES];
}

- (void)checkLegacyWalletOpensForViewingWithResponses:(NSArray *)responses rejectingProof:(BOOL)reject {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        self.responses = responses;
        UIViewController *launch = [[UIStoryboard storyboardWithName:@"MainStoryboard" bundle:nil] instantiateInitialViewController];
        // Intercept the final animation so this test never replaces the host window.
        Method show = class_getInstanceMethod(launch.class, NSSelectorFromString(@"showHotIconWithCompletion:"));
        __block NSUInteger openings = 0;
        IMP record = imp_implementationWithBlock(^(id controller, VoidBlock done) { openings++; });
        IMP original = method_setImplementation(show, record);
        @try {
            [launch loadViewIfNeeded];
            XCTAssertFalse(blocks.canOpenHotWallet);
            if (reject) {
                [self waitForRestoreProof:recorder];
                XCTAssertEqual(openings, 0u);
                if (recorder.verify) recorder.verify(NO);
                recorder.verify = nil;
            }
            [self waitForStoredWalletRead:blocks];
            XCTAssertEqual(self.requests.count, reject ? 4u : 3u);
            XCTAssertEqual(openings, 1u);
            XCTAssertNil(blocks.delegate);
            XCTAssertTrue(blocks.canOpenHotWallet);
            XCTAssertTrue(blocks.checkpointSourcesUnavailable);
            XCTAssertTrue(defaults.getDownloadSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertFalse(blocks.syncSpvFinish);
            XCTAssertFalse(recorder.running);
            XCTAssertNil([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"]);
        } @finally {
            method_setImplementation(show, original);
            imp_removeBlock(record);
        }
        // The home screen is created after the first failed verification.
        TestHotViewController *home = [TestHotViewController new];
        UILabel *label = [home installAlertLabel];
        [home viewWillAppear:NO];
        NSString *warning = NSLocalizedString(@"tip_spv_verification_pending", nil);
        XCTAssertNotEqualObjects(warning, @"tip_spv_verification_pending");
        XCTAssertEqualObjects(label.text, warning);
        XCTAssertFalse(label.hidden);
        XCTAssertNil([blocks valueForKey:@"spvRequest"]);

        // Previous peer state must not authorize spending or a destructive history reload.
        recorder.connected = YES;
        recorder.blocksRemainingForSend = @0;
        XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"no_sync_complete", nil));
        recorder.connected = NO;
        recorder.blocksRemainingForSend = nil;
        XCTAssertNil([peers stopPeerForTransactionReload]);
        XCTAssertFalse(peers.explicitlyStopped);
        XCTAssertFalse(recorder.running);
        [self.requests removeAllObjects];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        if (reject) {
            [peers networkChanged:ReachableViaWiFi];
        } else {
            XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected", nil));
        }
        [self waitForRestoreProof:recorder];
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
        XCTAssertNil([peers stopPeerForTransactionReload]);
        [home showAlert:nil]; // A refresh while the retry is still pending must keep the warning.
        XCTAssertEqualObjects(label.text, warning);
        XCTAssertFalse(label.hidden);
        XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
        if (recorder.verify) recorder.verify(YES);
        [self waitForExpectations:@[started] timeout:3];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertFalse(blocks.checkpointSourcesUnavailable);
        XCTAssertTrue(label.hidden); // No further reachability or sync progress event is required.
        [home showAlert:@"syncing"];
        XCTAssertEqualObjects(label.text, @"syncing");
        recorder.connected = YES;
        recorder.blocksRemainingForSend = @0;
        XCTAssertTrue([SendUtil canSendFromAddress:self.sendingAddress blockedMessage:^(NSString *message) {
            XCTFail(@"%@", message);
        }]);
        XCTAssertNotNil([peers stopPeerForTransactionReload]);
    }];
}

- (void)testLegacyWalletWarningWhenHomeFirstAppearsDuringRetry {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        if (recorder.verify) recorder.verify(NO);
        recorder.verify = nil;
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(blocks.checkpointSourcesUnavailable);
        blocks.delegate = nil;

        // Foreground resume can start another proof while the PIN still covers the launch screen.
        [self.requests removeAllObjects];
        [peers startPeer];
        [self waitForRestoreProof:recorder];
        XCTAssertFalse(blocks.checkpointSourcesUnavailable);
        XCTAssertFalse(blocks.syncSpvFinish);
        TestHotViewController *home = [TestHotViewController new];
        UILabel *label = [home installAlertLabel];
        [home viewWillAppear:NO];
        XCTAssertEqualObjects(label.text, NSLocalizedString(@"tip_spv_verification_pending", nil));
        XCTAssertFalse(label.hidden);
        XCTAssertFalse(recorder.running);

        XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
        if (recorder.verify) recorder.verify(YES);
        [self waitForExpectations:@[started] timeout:3];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertTrue(home.lblAlert.hidden);
        XCTAssertEqual(self.requests.count, 2u);
    }];
}

- (void)testLegacyWalletWarningWhenVerificationFailsWithHomeAlreadyOpen {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        TestHotViewController *home = [TestHotViewController new];
        UILabel *label = [home installAlertLabel];
        [home showAlert:nil];
        XCTAssertTrue(label.hidden);
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqualObjects(home.lblAlert.text, NSLocalizedString(@"tip_spv_verification_pending", nil));
        XCTAssertFalse(home.lblAlert.hidden);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testRejectedProofCannotOpenAnUnfinishedRestore {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        [defaults setDownloadSpvFinish:NO];
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        if (recorder.verify) recorder.verify(NO);
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 4u);
        XCTAssertEqual(self.failures, 1u);
        XCTAssertFalse(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.shouldShowSPVWarning);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testFailedRestoreCannotOpenWalletWithInvalidLocalTip {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [blocks valueForKey:@"blockChain"];
        chain.lastBlock.isMain = NO;
        blocks.delegate = self;
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.failures, 1u);
        XCTAssertFalse(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testUnavailableSourcesCannotOpenAnUnfinishedRestore {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        [defaults setDownloadSpvFinish:NO];
        blocks.delegate = self;
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 3u);
        XCTAssertEqual(self.failures, 1u);
        XCTAssertFalse(blocks.canOpenHotWallet);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testLegacyWalletReopensOnRestrictedCellularAfterAllSourcesFail {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        blocks.delegate = self;
        self.responses = @[];
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 3u);
        XCTAssertEqual(self.failures, 1u);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertFalse(blocks.syncSpvFinish);

        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [blocks setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testEmptyBlockDatabaseWaitsForWifiAndHonorsStopBeforeDownload {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        [[[walletClass(BTDatabaseManager.class) instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"delete from blocks"]);
        }];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [blocks setValue:chain forKey:@"blockChain"];
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        XCTAssertFalse(blocks.canOpenHotWallet);
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertNil(chain.lastBlock);
        XCTAssertEqual(self.failures, 1u);

        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [peers networkChanged:ReachableViaWiFi];
        XCTAssertNotNil([blocks valueForKey:@"spvRequest"]);
        [peers stopPeer];
        [self drainSPVQueue];
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertNil(chain.lastBlock);
        XCTAssertFalse(recorder.running);

        [peers clearPeerAndRestart];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 2u);
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, self.sampleBoundary.blockHash);
    }];
}

- (BTBlockChain *)prepareLegacyWalletWithHistoryOnly:(BlockUtil *)blocks {
    [[[walletClass(BTDatabaseManager.class) instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        XCTAssertTrue([db executeUpdate:@"delete from blocks"]);
        XCTAssertTrue([db executeUpdate:@"insert into txs(tx_hash,block_no) values('existing',100)"]);
    }];
    BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
    [blocks setValue:chain forKey:@"blockChain"];
    blocks.delegate = self;
    return chain;
}

- (void)testLockedInitialCheckpointWriteRetriesOffMainAndKeepsWalletHistory {
    self.walletDatabasePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [self prepareLegacyWalletWithHistoryOnly:blocks];
        FMDatabaseQueue *queue = [[walletClass(BTDatabaseManager.class) instance] getTxDbQueue];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        // Allow the upgrade checks to read the database, but block the first INSERT.
        FMDatabase *writer = [FMDatabase databaseWithPath:queue.path];
        __block LockedWalletReads reads = {0};
        XCTAssertTrue([writer open]);
        XCTAssertTrue([writer executeUpdate:@"begin immediate"]);
        [queue inDatabase:^(FMDatabase *db) {
            sqlite3_busy_handler(db.sqliteHandle, recordLockedWalletRead, &reads);
        }];
        @try {
            [blocks syncSpvBlock];
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
            XCTAssertEqual(self.requests.count, 2u);
            XCTAssertGreaterThan(reads.attempts, 0u);
            XCTAssertFalse(reads.onMainThread);
            XCTAssertNil(chain.lastBlock);
            XCTAssertFalse(defaults.getDownloadSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertEqual(self.failures, 1u);
        } @finally {
            [writer rollback];
            [writer close];
            [queue inDatabase:^(FMDatabase *db) { sqlite3_busy_handler(db.sqliteHandle, NULL, NULL); }];
        }
        [self.requests removeAllObjects];
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertEqual(self.successes, 1u);
        XCTAssertEqual(chain.getBlockCount, 1);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, self.sampleBoundary.blockHash);
    }];
    [NSFileManager.defaultManager removeItemAtPath:self.walletDatabasePath error:nil];
}

- (void)testStopAfterInitialCheckpointCommitIgnoresCompletionAndRetries {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [self prepareLegacyWalletWithHistoryOnly:blocks];
        BTBlock *seed = self.earlierBoundary;
        self.responses = @[@(seed.blockNo + 5), @[[self mempoolBlock:seed]]];
        // Queue the stop ahead of the main-thread completion, after SQLite has committed.
        Method save = class_getInstanceMethod(walletClass(BTBlockChain.class), @selector(addSPVBlock:));
        IMP original = method_getImplementation(save);
        IMP stop = imp_implementationWithBlock(^BOOL(BTBlockChain *stored, BTBlock *block) {
            XCTAssertFalse(NSThread.isMainThread);
            BOOL saved = ((BOOL (*)(id, SEL, id))original)(stored, @selector(addSPVBlock:), block);
            dispatch_async(dispatch_get_main_queue(), ^{ [peers stopPeer]; });
            return saved;
        });
        method_setImplementation(save, stop);
        @try {
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
            [self drainSPVQueue];
        } @finally {
            method_setImplementation(save, original);
            imp_removeBlock(stop);
        }
        XCTAssertTrue(peers.explicitlyStopped);
        XCTAssertNil(chain.lastBlock);
        XCTAssertEqual(chain.getBlockCount, 1);
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertEqual(self.successes + self.failures, 0u);

        // The API advanced while stopped. The already committed checkpoint must still be usable.
        [self.requests removeAllObjects];
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [peers clearPeerAndRestart];
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertEqual(chain.getBlockCount, 1);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)testWifiReturnsBeforeInitialCheckpointWriteFinishes {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [self prepareLegacyWalletWithHistoryOnly:blocks];
        BTBlock *seed = self.sampleBoundary;
        self.responses = @[@(seed.blockNo + 5), @[[self mempoolBlock:seed]]];
        XCTestExpectation *writing = [self expectationWithDescription:@"first checkpoint write started"];
        dispatch_semaphore_t resume = dispatch_semaphore_create(0);
        Method save = class_getInstanceMethod(walletClass(BTBlockChain.class), @selector(addSPVBlock:));
        IMP original = method_getImplementation(save);
        IMP pause = imp_implementationWithBlock(^BOOL(BTBlockChain *stored, BTBlock *block) {
            [writing fulfill];
            long result = dispatch_semaphore_wait(resume, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
            XCTAssertEqual(result, 0L, @"Network recovery blocked the main thread");
            return ((BOOL (*)(id, SEL, id))original)(stored, @selector(addSPVBlock:), block);
        });
        method_setImplementation(save, pause);
        @try {
            [blocks syncSpvBlock];
            [self waitForExpectations:@[writing] timeout:3];
            recorder.currentReachabilityStatus = NotReachable;
            [peers networkChanged:NotReachable];
            XCTAssertNil([blocks valueForKey:@"spvRequest"]);
            [self.requests removeAllObjects];
            self.responses = @[]; // All checkpoint sources are unavailable on reconnect.
            recorder.currentReachabilityStatus = ReachableViaWiFi;
            [peers networkChanged:ReachableViaWiFi];
            XCTAssertFalse(defaults.getDownloadSpvFinish);
            dispatch_semaphore_signal(resume);
            [self waitForStoredWalletRead:blocks];
        } @finally {
            method_setImplementation(save, original);
            imp_removeBlock(pause);
        }
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertEqual(chain.getBlockCount, 1);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, seed.blockHash);
        XCTAssertEqual(self.successes, 1u);
        XCTAssertEqual(self.failures, 0u);
    }];
}

- (void)testStoppingEmptyWalletIgnoresInFlightHeightEvenAfterRestart {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        [[[walletClass(BTDatabaseManager.class) instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"delete from blocks"]);
        }];
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [blocks setValue:chain forKey:@"blockChain"];
        blocks.delegate = self;
        TestSPVApi *api = (TestSPVApi *)[BitherApi instance];
        __block void (^late)(id);
        XCTestExpectation *lookup = [self expectationWithDescription:@"first height lookup started"];
        api.fetch = ^(NSString *url, void (^reply)(id)) {
            [self.requests addObject:url];
            if (self.requests.count == 1) {
                late = reply;
                [lookup fulfill];
            }
            else reply(nil);
        };
        [blocks syncSpvBlock];
        [self waitForExpectations:@[lookup] timeout:3];
        XCTAssertNotNil(late);
        [peers stopPeer];
        [peers clearPeerAndRestart];
        if (late) late(@(self.sampleBoundary.blockNo + 5));
        late = nil;
        XCTAssertEqual(self.requests.count, 1u);
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 4u);
        XCTAssertNil(chain.lastBlock);
        XCTAssertFalse(blocks.syncSpvFinish);
    }];
}

- (void)checkLegacyWalletWaitingOnNetwork:(NetworkStatus)status wifiOnly:(BOOL)wifiOnly {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        [defaults setSyncBlockOnlyWifi:wifiOnly];
        recorder.currentReachabilityStatus = status;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        BTBlockChain *chain = [blocks valueForKey:@"blockChain"];
        [blocks syncSpvBlock];
        XCTAssertTrue(blocks.canOpenHotWallet);
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertNil(chain.spvCheckpoint);
        [peers networkChanged:NotReachable];
        if (wifiOnly) {
            recorder.currentReachabilityStatus = ReachableViaWWAN;
            [peers networkChanged:ReachableViaWWAN];
            XCTAssertEqualObjects(self.blockedSendMessage, NSLocalizedString(@"tip_no_peers_connected", nil));
        }
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertFalse(recorder.running);

        recorder.currentReachabilityStatus = wifiOnly ? ReachableViaWiFi : ReachableViaWWAN;
        [peers networkChanged:recorder.currentReachabilityStatus];
        [peers networkChanged:recorder.currentReachabilityStatus];
        [self waitForRestoreProof:recorder];
        XCTAssertEqual(self.requests.count, 2u);
        XCTAssertNotNil(recorder.verify);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
        if (!recorder.verify) return;
        XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
        recorder.verify(YES);
        [self waitForExpectations:@[started] timeout:3];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, self.blockAfterSampleBoundary.blockHash);
        XCTAssertEqualObjects(chain.spvCheckpoint.blockHash, self.sampleBoundary.blockHash);
    }];
}

- (void)testLegacyWalletOnCellularWaitsForWifiBeforeResumingRestore {
    [self checkLegacyWalletWaitingOnNetwork:ReachableViaWWAN wifiOnly:YES];
}

- (void)testLegacyWalletOfflineResumesRestoreOnWifi {
    [self checkLegacyWalletWaitingOnNetwork:NotReachable wifiOnly:YES];
}

- (void)testLegacyWalletOfflineResumesRestoreOnAllowedCellular {
    [self checkLegacyWalletWaitingOnNetwork:NotReachable wifiOnly:NO];
}

- (void)testLegacyWalletKeepsRetryVisibleIfWifiDropsDuringLaunch {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        UIViewController *launch = [[UIStoryboard storyboardWithName:@"MainStoryboard" bundle:nil] instantiateInitialViewController];
        [launch loadViewIfNeeded];
        XCTAssertFalse(blocks.canOpenHotWallet);
        XCTAssertEqualObjects(blocks.delegate, launch);
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [self waitForStoredWalletRead:blocks];
        UIView *retry = [launch valueForKey:@"vHotRetry"];
        XCTAssertNotNil(retry);
        XCTAssertFalse(retry.hidden);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertEqual(self.requests.count, 0u);
    }];
}

- (void)testLegacyWalletWaitRequiresAnInitializedHotWalletAndRespectsStop {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [defaults setDownloadSpvFinish:NO];
        XCTAssertFalse(blocks.canOpenHotWallet);
        [defaults setDownloadSpvFinish:YES];
        XCTAssertTrue(blocks.canOpenHotWallet);
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [[BTSettings instance] setAppMode:COLD];
        [peers networkChanged:ReachableViaWiFi];
        [[BTSettings instance] setAppMode:HOT];
        [peers stopPeer];
        [peers networkChanged:ReachableViaWiFi];
        [self drainSPVQueue];
        XCTAssertEqualObjects(recorder.events, (@[@"stop"]));
        XCTAssertEqual(self.requests.count, 0u);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
    }];
}

- (void)testLegacyWalletCanReopenOnRestrictedCellularDuringAnUnfinishedProof {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        XCTAssertNotNil(recorder.verify);
        recorder.verify = nil; // Termination loses the pending reply.
        recorder.currentReachabilityStatus = ReachableViaWWAN; // Wi-Fi only, no offline launch shortcut.
        BlockUtil *reopened = [BlockUtil new];
        [reopened setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
        XCTAssertTrue(reopened.canOpenHotWallet);
        XCTAssertFalse(reopened.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
        XCTAssertFalse(recorder.running);
    }];
}

- (void)testLegacyWalletRetriesAfterLosingWifiDuringProofAndIgnoresLateSuccess {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        recorder.currentReachabilityStatus = NotReachable;
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        // Foreground startup can retry before the reachability notification arrives.
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        void (^previous)(BOOL) = recorder.verify;
        XCTAssertNotNil(previous);
        recorder.verify = nil;
        recorder.currentReachabilityStatus = ReachableViaWWAN;
        [peers networkChanged:ReachableViaWWAN];
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        [self.requests removeAllObjects];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [peers networkChanged:ReachableViaWiFi];
        [self waitForRestoreProof:recorder];
        XCTAssertNotNil(recorder.verify);
        if (previous) previous(YES);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
        if (!recorder.verify) return;
        XCTestExpectation *started = [self keyValueObservingExpectationForObject:recorder keyPath:@"running" expectedValue:@YES];
        recorder.verify(YES);
        [self waitForExpectations:@[started] timeout:3];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertTrue(recorder.doneSyncFromSPV);
    }];
}

- (void)testLegacyWalletDoesNotFetchBoundaryAfterWifiLossBeforeNotification {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        TestSPVApi *api = (TestSPVApi *)[BitherApi instance];
        api.fetch = ^(NSString *url, void (^reply)(id)) {
            [self.requests addObject:url];
            recorder.currentReachabilityStatus = ReachableViaWWAN;
            reply(@(self.sampleBoundary.blockNo + 5));
        };
        [blocks syncSpvBlock];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.requests.count, 1u);
        XCTAssertTrue(blocks.canOpenHotWallet);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertFalse(recorder.running);
        // An unfinished retry needs the same network policy, without gaining offline access.
        [defaults setDownloadSpvFinish:NO];
        recorder.currentReachabilityStatus = ReachableViaWiFi;
        [blocks syncSpvBlock];
        [self drainSPVQueue];
        XCTAssertEqual(self.requests.count, 2u);
        XCTAssertFalse(blocks.canOpenHotWallet);
    }];
}

- (void)testStoppingLegacyWalletCancelsQueuedResumeAndPendingProof {
    for (NSNumber *duringProof in @[@NO, @YES]) {
        [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
            recorder.currentReachabilityStatus = NotReachable;
            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
            self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
            recorder.currentReachabilityStatus = ReachableViaWiFi;
            [peers networkChanged:ReachableViaWiFi];
            if (duringProof.boolValue) [self waitForRestoreProof:recorder];
            [peers stopPeer];
            [peers networkChanged:ReachableViaWiFi];
            [self drainSPVQueue];
            XCTAssertEqual(self.requests.count, duringProof.boolValue ? 2u : 0u);
            XCTAssertEqual(recorder.verify != nil, duringProof.boolValue);
            if (recorder.verify) recorder.verify(YES);
            XCTAssertFalse(blocks.syncSpvFinish);
            XCTAssertTrue(defaults.getDownloadSpvFinish);
            XCTAssertFalse(recorder.running);
        }];
    }
}

- (void)testLockedDatabaseAfterProofNeverWaitsOnMainAndAllowsRetry {
    self.walletDatabasePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        FMDatabaseQueue *queue = [[walletClass(BTDatabaseManager.class) instance] getTxDbQueue];
        FMDatabase *writer = [FMDatabase databaseWithPath:queue.path];
        __block LockedWalletReads reads = {0};
        XCTAssertTrue([writer open]);
        XCTAssertTrue([writer executeUpdate:@"begin exclusive"]);
        [queue inDatabase:^(FMDatabase *db) {
            sqlite3_busy_handler(db.sqliteHandle, recordLockedWalletRead, &reads);
        }];
        @try {
            if (recorder.verify) recorder.verify(YES);
            [self waitForStoredWalletRead:blocks];
            XCTAssertEqual(reads.attempts, 1u);
            XCTAssertFalse(reads.onMainThread);
            XCTAssertEqual(self.failures, 1u);
            XCTAssertTrue(defaults.getDownloadSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertFalse(blocks.canOpenHotWallet);
            XCTAssertFalse(blocks.syncSpvFinish);
            XCTAssertNil([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"]);
        } @finally {
            [writer rollback];
            [writer close];
            [queue inDatabase:^(FMDatabase *db) { sqlite3_busy_handler(db.sqliteHandle, NULL, NULL); }];
        }
        recorder.verify = nil;
        [self.requests removeAllObjects];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        if (recorder.verify) recorder.verify(YES);
        [self waitForStoredWalletRead:blocks];
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
    }];
}

- (void)testProofChecksLocalBoundaryOffMainAndKeepsOriginalCheckpointFormat {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        // The tip is unchanged, but the boundary is available by the time the proof arrives.
        BTBlock *seed = self.sampleBoundary;
        seed.isMain = YES;
        [[walletClass(BTBlockProvider.class) instance] addBlock:seed];
        Method read = class_getInstanceMethod(walletClass(BTBlockProvider.class), @selector(getMainChainBlock:));
        IMP original = method_getImplementation(read);
        __block NSUInteger reads = 0;
        IMP lookup = imp_implementationWithBlock(^BTBlock *(id provider, NSData *hash) {
            XCTAssertFalse(NSThread.isMainThread);
            reads++;
            return ((id (*)(id, SEL, id))original)(provider, @selector(getMainChainBlock:), hash);
        });
        method_setImplementation(read, lookup);
        @try {
            if (recorder.verify) recorder.verify(YES);
            [self waitForStoredWalletRead:blocks];
        } @finally {
            method_setImplementation(read, original);
            imp_removeBlock(lookup);
        }
        XCTAssertEqual(reads, 1u);
        XCTAssertTrue(blocks.syncSpvFinish);
        XCTAssertEqual([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"].length, 116u);
        XCTAssertEqualObjects([[walletClass(BTBlockChain.class) new] spvCheckpoint].blockHash, seed.blockHash);
    }];
}

- (void)testProofCannotBeAppliedToAReopenedWalletWithTheSameTip {
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        blocks.delegate = self;
        self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
        [blocks syncSpvBlock];
        [self waitForRestoreProof:recorder];
        BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
        if (recorder.verify) recorder.verify(YES);
        // Replace the chain before the main queue can apply the background read.
        [blocks setValue:reopened forKey:@"blockChain"];
        [self waitForStoredWalletRead:blocks];
        XCTAssertEqual(self.failures, 1u);
        XCTAssertFalse(blocks.syncSpvFinish);
        XCTAssertTrue(defaults.getDownloadSpvFinish);
        XCTAssertNil(reopened.spvCheckpoint);
        XCTAssertNil([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"]);
    }];
}

- (void)testStoppingDuringTipReadPreventsSavingOrRetryingTheProof {
    for (NSNumber *verified in @[@NO, @YES]) {
        [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
            self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
            [blocks syncSpvBlock];
            [self waitForRestoreProof:recorder];
            XCTAssertNotNil(recorder.verify);
            // A background import can stop peers while the proof callback waits on SQLite.
            Method read = class_getInstanceMethod(walletClass(BTBlockProvider.class), @selector(getLastBlock));
            IMP original = method_getImplementation(read);
            XCTestExpectation *stopped = [self expectationWithDescription:@"import stopped the pending proof"];
            IMP stop = imp_implementationWithBlock(^BTBlock *(id provider) {
                BTBlock *tip = ((id (*)(id, SEL))original)(provider, @selector(getLastBlock));
                XCTAssertFalse(NSThread.isMainThread);
                [peers stopPeer];
                dispatch_async(dispatch_get_main_queue(), ^{ [stopped fulfill]; });
                return tip;
            });
            method_setImplementation(read, stop);
            @try {
                if (recorder.verify) recorder.verify(verified.boolValue);
                [self waitForExpectations:@[stopped] timeout:3];
                [self drainSPVQueue];
            } @finally {
                method_setImplementation(read, original);
                imp_removeBlock(stop);
            }
            XCTAssertTrue(peers.explicitlyStopped);
            XCTAssertEqual(self.requests.count, 2u);
            XCTAssertFalse(blocks.syncSpvFinish);
            XCTAssertTrue(defaults.getDownloadSpvFinish);
        }];
    }
}

- (void)testQueuedHostStartupCannotUseTheNextTestWallet {
    __block BlockUtil *previous;
    [self withLegacyWalletMissingBoundary:^(BlockUtil *blocks, PeerUtil *peers, PeerRestartRecorder *recorder, UserDefaultsUtil *defaults) {
        previous = [BlockUtil instance];
    }];
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            [previous syncSpvBlock]; // The host retained its old receiver across teardown.
            [self drainSPVQueue];
            XCTAssertEqual(self.requests.count, 0u);
        }];
    }];
}

- (void)testInterruptedCheckpointRetriesOffMainAndIgnoresAReopenedWallet {
    self.readingStoredWallet = YES;
    self.walletDatabasePath = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            XCTAssertTrue([[walletClass(BTBlockChain.class) new] addSPVBlock:self.sampleBoundary]);
            [defaults setDownloadSpvFinish:NO];
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
            recorder.readStoredSyncFlag = YES;
            recorder.allSyncComplete = NO;
            recorder.allAddresses = @[[BTAddress new]];
            BlockUtil *blocks = [BlockUtil new];
            blocks.delegate = self;
            [blocks setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            FMDatabase *writer = [FMDatabase databaseWithPath:queue.path];
            __block LockedWalletReads reads = {0};
            XCTAssertTrue([writer open]);
            XCTAssertTrue([writer executeUpdate:@"begin exclusive"]);
            [queue inDatabase:^(FMDatabase *db) {
                sqlite3_busy_handler(db.sqliteHandle, recordLockedWalletRead, &reads);
            }];
            @try {
                [blocks syncSpvBlock];
                [blocks syncSpvBlock];
                [self waitForStoredWalletRead:blocks];
                XCTAssertEqual(reads.attempts, 1u);
                XCTAssertFalse(reads.onMainThread);
                XCTAssertFalse(defaults.getDownloadSpvFinish);
                XCTAssertTrue(recorder.doneSyncFromSPV);
                XCTAssertEqual(self.failures, 1u);
            } @finally {
                [writer rollback];
                [writer close];
                [queue inDatabase:^(FMDatabase *db) { sqlite3_busy_handler(db.sqliteHandle, NULL, NULL); }];
            }

            // Replace the chain after the read is scheduled but before its result can be applied.
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            [blocks syncSpvBlock];
            dispatch_async(dispatch_get_main_queue(), ^{ [blocks setValue:reopened forKey:@"blockChain"]; });
            [self waitForStoredWalletRead:blocks];
            XCTAssertFalse(defaults.getDownloadSpvFinish);
            XCTAssertTrue(recorder.doneSyncFromSPV);
            XCTAssertEqual(self.failures, 2u);

            [blocks syncSpvBlock];
            [self waitForStoredWalletRead:blocks];
            XCTAssertTrue(blocks.syncSpvFinish);
            XCTAssertFalse(recorder.doneSyncFromSPV);
            XCTAssertEqual(self.successes, 1u);
            XCTAssertEqual(self.requests.count, 0u);
            XCTAssertEqual(reopened.getBlockCount, 1);
        }];
    }];
    [NSFileManager.defaultManager removeItemAtPath:self.walletDatabasePath error:nil];
}

- (void)testLegacyCheckpointKeepsTransactionSyncWhileAddressesLoad {
    self.readingStoredWallet = YES;
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            XCTAssertTrue([[walletClass(BTBlockChain.class) new] addSPVBlock:self.sampleBoundary]);
            XCTAssertEqual([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"].length, 116u);
            recorder.readStoredSyncFlag = YES;
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
            for (NSNumber *ready in @[@NO, @YES]) {
                recorder.isReady = recorder.allSyncComplete = ready.boolValue;
                [defaults setDownloadSpvFinish:NO];
                BlockUtil *util = [BlockUtil new];
                util.delegate = self;
                [util setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
                [util syncSpvBlock];
                [self waitForStoredWalletRead:util];
                XCTAssertTrue(util.syncSpvFinish);
                XCTAssertTrue(recorder.doneSyncFromSPV);
                XCTAssertEqual(self.requests.count, 0u);
            }
        }];
    }];
}

- (void)testLegacyCheckpointKeepsTransactionSyncWithPartiallySyncedAddresses {
    self.readingStoredWallet = YES;
    [self withHotPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            BTBlock *tip = self.sampleBoundary;
            tip.isMain = YES;
            [[walletClass(BTBlockProvider.class) instance] addBlock:tip];
            // The earlier restore saved only the checkpoint header before the app was interrupted.
            XCTAssertTrue([[walletClass(BTBlockChain.class) new] useSPVCheckpoint:tip]);
            XCTAssertEqual([NSUserDefaults.standardUserDefaults dataForKey:@"bitheri.mainnet.spvCheckpoint.v1"].length, 116u);
            recorder.readStoredSyncFlag = YES;
            recorder.allSyncComplete = NO;
            void (^retry)(BOOL, BOOL) = ^(BOOL wasDone, BOOL expectedDone) {
                [NSUserDefaults.standardUserDefaults setBool:wasDone forKey:@"bitheri_done_sync_from_spv"];
                [defaults setDownloadSpvFinish:NO];
                BlockUtil *util = [BlockUtil new];
                util.delegate = self;
                [util setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
                [util syncSpvBlock];
                [self waitForStoredWalletRead:util];
                XCTAssertTrue(util.syncSpvFinish);
                XCTAssertEqual(recorder.doneSyncFromSPV, expectedDone);
                XCTAssertEqual(self.requests.count, 0u);
            };
            BTAddress *synced = [BTAddress new];
            synced.isSyncComplete = YES;
            recorder.allAddresses = @[[BTAddress new], synced];
            retry(YES, YES);
            retry(NO, NO);
            recorder.allAddresses = @[[BTAddress new]];
            retry(YES, NO);

            // The backup can retain transactions even when every address is pending a refresh.
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values('existing',?)", @(tip.blockNo - 1)]));
            }];
            retry(YES, YES);
            retry(NO, NO);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"delete from txs where tx_hash='existing'"]);
            }];

            // A monitored account can itself contain both synced and pending paths.
            recorder.allAddresses = @[];
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:[[walletClass(BTDatabaseManager.class) instance] valueForKey:@"hdAccountAddressSql"]]);
                XCTAssertTrue([db executeUpdate:@"insert into hd_account_addresses "
                               "(hd_account_id,path_type,address_index,is_issued,address,pub,is_synced) values "
                               "(1,0,0,0,'pending','pub',0),(1,9,0,0,'synced','pub',1),(2,0,0,0,'other','pub',1)"]);
            }];
            recorder.hdAccountMonitored = [walletClass(BTHDAccount.class) new];
            [recorder.hdAccountMonitored setValue:@1 forKey:@"hdAccountId"];
            XCTAssertFalse(recorder.hdAccountMonitored.isSyncComplete);
            retry(YES, YES);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"update hd_account_addresses set is_synced=0 where hd_account_id=1"]);
            }];
            retry(YES, NO);
        }];
    }];
}

- (void)checkRestoreRetryWithInitialSyncComplete:(BOOL)complete atBoundary:(BOOL)atBoundary pendingAddress:(BOOL)pending {
    self.readingStoredWallet = YES;
    [self withSendPeers:^(PeerUtil *peers, PeerRestartRecorder *recorder) {
        [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
            // A partial backup can retain a single block, including the boundary itself.
            BTBlock *tip = atBoundary ? self.sampleBoundary : self.blockAfterSampleBoundary;
            tip.isMain = YES;
            [[walletClass(BTBlockProvider.class) instance] addBlock:tip];
            if (atBoundary) {
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values('existing',?)", @(tip.blockNo - 1)]));
                }];
            }
            [defaults setSyncBlockOnlyWifi:NO];
            [defaults setDownloadSpvFinish:!atBoundary];
            [NSUserDefaults.standardUserDefaults setBool:complete forKey:@"bitheri_done_sync_from_spv"];
            recorder.readStoredSyncFlag = YES;
            recorder.allSyncComplete = complete && !pending;
            if (pending) {
                BTAddress *synced = [BTAddress new];
                synced.isSyncComplete = YES;
                recorder.allAddresses = @[synced, [BTAddress new]];
            }
            BlockUtil *util = [BlockUtil new];
            util.delegate = self;
            [util setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            self.responses = @[];
            [util syncSpvBlock];
            [self waitForStoredWalletRead:util];
            XCTAssertEqual(self.failures, 1u);
            XCTAssertEqual(defaults.getDownloadSpvFinish, !atBoundary);
            XCTAssertFalse(util.syncSpvFinish);
            XCTAssertEqual(recorder.doneSyncFromSPV, complete);

            [self.requests removeAllObjects];
            self.responses = @[@(self.sampleBoundary.blockNo + 5), @[[self mempoolBlock:self.sampleBoundary]]];
            BTBlockChain *reopened = [walletClass(BTBlockChain.class) new];
            [util setValue:reopened forKey:@"blockChain"];
            [util syncSpvBlock];
            [self waitForRestoreProof:recorder];
            XCTAssertFalse(util.syncSpvFinish);
            XCTAssertEqual(recorder.doneSyncFromSPV, complete);
            XCTAssertNotNil(recorder.verify);
            if (recorder.verify) recorder.verify(YES);
            [self waitForStoredWalletRead:util];
            XCTAssertTrue(util.syncSpvFinish);
            XCTAssertEqual(recorder.doneSyncFromSPV, complete);
            XCTAssertEqualObjects(reopened.lastBlock.blockHash, tip.blockHash);
            XCTAssertEqualObjects(reopened.spvCheckpoint.blockHash, self.sampleBoundary.blockHash);
            XCTAssertEqual(self.successes, 1u);

            // A second launch must not require another API or peer proof for the same backup.
            // Simulate termination after the verified boundary was saved but before the finish flag.
            if (atBoundary) [defaults setDownloadSpvFinish:NO];
            [self.requests removeAllObjects];
            self.responses = @[];
            recorder.verify = nil;
            BTBlockChain *nextLaunch = [walletClass(BTBlockChain.class) new];
            [util setValue:nextLaunch forKey:@"blockChain"];
            [util syncSpvBlock];
            [self waitForStoredWalletRead:util];
            XCTAssertTrue(util.syncSpvFinish);
            XCTAssertEqualObjects(nextLaunch.spvCheckpoint.blockHash, self.sampleBoundary.blockHash);
            XCTAssertEqualObjects(nextLaunch.lastBlock.blockHash, tip.blockHash);
            XCTAssertEqual(nextLaunch.getBlockCount, 1);
            XCTAssertEqual(recorder.doneSyncFromSPV, complete);
            XCTAssertEqual(self.requests.count, 0u);
            XCTAssertNil(recorder.verify);
            XCTAssertEqual(self.successes, 2u);

            // A changed database must not inherit the proof, even with the same stored hash.
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"update blocks set block_nonce=block_nonce+1"]);
            }];
            [util setValue:[walletClass(BTBlockChain.class) new] forKey:@"blockChain"];
            XCTAssertFalse(util.syncSpvFinish);
        }];
    }];
}

- (void)testRestoreRetryKeepsTransactionSyncForAnExistingWallet {
    [self checkRestoreRetryWithInitialSyncComplete:YES atBoundary:NO pendingAddress:NO];
}

- (void)testInterruptedRestoreAtSingleBoundaryKeepsTransactionSync {
    [self checkRestoreRetryWithInitialSyncComplete:YES atBoundary:YES pendingAddress:NO];
}

- (void)testInterruptedRestoreAtSingleBoundaryWithPendingAddressKeepsTransactionSync {
    [self checkRestoreRetryWithInitialSyncComplete:YES atBoundary:YES pendingAddress:YES];
}

- (void)testRestoreRetryKeepsHeaderSyncForAnUnfinishedWallet {
    [self checkRestoreRetryWithInitialSyncComplete:NO atBoundary:NO pendingAddress:NO];
}

- (void)testRestoredDatabaseWaitsForProofOfItsPersistedTip {
    self.readingStoredWallet = YES;
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *tip = self.firstAfterEarlierBoundary;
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
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"bitheri_done_sync_from_spv"];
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
        __block XCTestExpectation *nextProof = nil;
        Method method = class_getInstanceMethod(walletClass(BTPeerManager.class), @selector(verifyRestoredTip:checkpoint:completion:));
        IMP verify = imp_implementationWithBlock(^(id manager, BTBlock *requested, BTBlock *checkpoint, void (^completion)(BOOL)) {
            candidate = checkpoint;
            XCTAssertEqualObjects(requested.blockHash, tip.blockHash);
            reply = [completion copy];
            [nextProof fulfill];
        });
        IMP original = method_setImplementation(method, verify);
        @try {
            // A foreground resume in the host must leave this backup and its sync flags alone.
            [[BlockUtil instance] syncSpvBlock];
            [self drainSPVQueue];
            XCTAssertTrue([NSUserDefaults.standardUserDefaults boolForKey:@"bitheri_done_sync_from_spv"]);
            XCTAssertEqual(self.requests.count, 0u);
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
                XCTAssertTrue([NSUserDefaults.standardUserDefaults boolForKey:@"bitheri_done_sync_from_spv"]);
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
                    nextProof = [self expectationWithDescription:@"retry the next distinct checkpoint"];
                    if (reject) reject(NO);
                    [self waitForExpectations:@[nextProof] timeout:3];
                    nextProof = nil;
                    XCTAssertNotNil(reply);
                    XCTAssertTrue([self.requests.lastObject containsString:@"bithernet"]);
                    XCTAssertNil(chain.spvCheckpoint);
                    XCTAssertEqual(self.failures, 2u);
                }
                XCTAssertEqualObjects(candidate.blockHash, self.sampleBoundary.blockHash);
                if (reply) reply(attempt != 0);
                reply = nil;
                [self waitForStoredWalletRead:util];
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
            BTBlock *next = self.secondAfterEarlierBoundary;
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

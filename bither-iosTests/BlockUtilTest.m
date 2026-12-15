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
#import "PeerUtil.h"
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
@end

@interface PeerRestartRecorder : NSObject
@property(strong) NSMutableArray *events;
@end

@implementation PeerRestartRecorder
- (void)clearPeers { [self.events addObject:@"clear"]; }
- (void)start { [self.events addObject:@"start"]; }
- (void)startPeer { [self.events addObject:@"resume"]; }
@end

@interface BlockUtilTest : XCTestCase <DowloadSpvDelegate>
@property NSUInteger successes;
@property NSUInteger failures;
@end

@implementation BlockUtilTest

- (void)success { self.successes++; }
- (void)error { self.failures++; }

- (void)withWalletDatabase:(void (^)(FMDatabaseQueue *, UserDefaultsUtil *))test {
    BTDatabaseManager *manager = [walletClass(BTDatabaseManager.class) instance];
    FMDatabaseQueue *queue = [FMDatabaseQueue databaseQueueWithPath:@":memory:"];
    [queue inDatabase:^(FMDatabase *db) {
        XCTAssertTrue([db executeUpdate:[manager valueForKey:@"blocksSql"]]);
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
    method_setImplementation(method, isolated);
    @try {
        test(queue, defaults);
    } @finally {
        method_setImplementation(method, original);
        imp_removeBlock(isolated);
        [defaults setDownloadSpvFinish:previousFlag];
        [queue close];
    }
}

- (void)testCheckpointMustBeVerifiedAndCommittedBeforeCompletion {
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlockChain *chain = [walletClass(BTBlockChain.class) new];
        [util setValue:chain forKey:@"blockChain"];
        util.delegate = self;
        [defaults setDownloadSpvFinish:YES]; // Older builds could leave a flag with an empty database.
        XCTAssertFalse(util.syncSpvFinish);

        BTBlock *seed = [BTBlock mainnetCheckpoint];
        NSMutableData *wire = [seed.toDataWithHash mutableCopy];
        ((uint8_t *)wire.mutableBytes)[79] ^= 1;
        BTBlock *wrong = [BTBlock blockWithMessage:wire];
        wrong.blockNo = seed.blockNo;
        [util finishDownloadingBlock:wrong];
        XCTAssertFalse(defaults.getDownloadSpvFinish);
        XCTAssertEqual(self.failures, 1u);
        [wrong setValue:seed.blockHash forKey:@"blockHash"];
        XCTAssertFalse([chain addSPVBlock:wrong]); // A supplied hash cannot override the serialized header.
        BTBlock *misplaced = [BTBlock mainnetCheckpoint];
        misplaced.blockNo += BLOCK_DIFFICULTY_INTERVAL;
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
        [util syncSpvBlock];
        [self expectationForPredicate:[NSPredicate predicateWithFormat:@"successes == 1"] evaluatedWithObject:self handler:nil];
        [self waitForExpectationsWithTimeout:3 handler:nil];
        XCTAssertTrue(util.syncSpvFinish);
        XCTAssertEqual(self.successes, 1u);
        XCTAssertEqualObjects(chain.lastBlock.blockHash, BTC_HEADER_CHECKPOINT_HASH);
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
            for (int i = 0; i < 2; i++) {
                [defaults setDownloadSpvFinish:NO];
                [peers clearPeerAndRestart];
                XCTAssertFalse(util.syncSpvFinish);
                [self drainSPVQueue];
                XCTAssertTrue(util.syncSpvFinish);
                XCTAssertEqual(chain.getBlockCount, 1);
                XCTAssertEqualObjects(chain.lastBlock.blockHash, BTC_HEADER_CHECKPOINT_HASH);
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

- (void)testRestoredDatabaseWaitsForProofOfItsPersistedTip {
    BlockUtil *util = [BlockUtil new];
    [self withWalletDatabase:^(FMDatabaseQueue *queue, UserDefaultsUtil *defaults) {
        BTBlock *tip = [BTBlock blockWithMessage:(@"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e184101000000000000000000"
                                                  @"1e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22").hexToData];
        tip.blockNo = BTC_HEADER_CHECKPOINT_HEIGHT + 1;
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

        __block void (^reply)(BOOL) = nil;
        Method method = class_getInstanceMethod(walletClass(BTPeerManager.class), @selector(verifyRestoredTip:completion:));
        IMP verify = imp_implementationWithBlock(^(id manager, BTBlock *requested, void (^completion)(BOOL)) {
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
                XCTAssertEqual(chain.getBlockCount, 5001);
                XCTAssertNil([chain getBlock:BTC_HEADER_CHECKPOINT_HASH]);
                if (attempt == 1) {
                    [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue(([db executeUpdate:@"update blocks set block_no=block_no+1 where block_no=?", @(tip.blockNo)])); }];
                }
                if (reply) reply(attempt != 0);
                reply = nil;
                if (attempt == 1) {
                    XCTAssertFalse(defaults.getDownloadSpvFinish);
                    [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue(([db executeUpdate:@"update blocks set block_no=block_no-1 where block_no=?", @(tip.blockNo + 1)])); }];
                }
            }
            XCTAssertTrue(util.syncSpvFinish);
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

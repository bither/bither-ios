//  BlockUtil.m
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


#import "BlockUtil.h"
#import "BTBlockChain.h"
#import "BitherSetting.h"
#import "BitherApi.h"
#import "BTPeerManager.h"
#import "BTBlockProvider.h"
#import "BTAddressManager.h"
#import "BTDatabaseManager.h"
#import "FMDatabaseAdditions.h"
#import "NetworkUtil.h"
#import "PeerUtil.h"

// This is the same persisted flag read by BTPeerManager.doneSyncFromSPV.
extern NSString *const BITHERI_DONE_SYNC_FROM_SPV;

// Older Bitheri pods store only the checkpoint header.
@interface BTBlockChain (VerifiedRestore)
- (BOOL)restoreMissingTipFromChain:(BTBlockChain *)stored;
- (BOOL)useSPVCheckpoint:(BTBlock *)block forVerifiedTip:(BTBlock *)tip;
- (BOOL)restoredAtCheckpoint;
@end

@interface BTBlockProvider (CheckpointRead)
- (BTBlock *)getSPVBlockForHeight:(uint32_t)height readFailed:(BOOL *)readFailed;
@end

@interface BlockUtil ()

@property(nonatomic, strong) BTBlockChain *blockChain;
// A new set invalidates stale callbacks and tracks the checkpoints tried during this recovery.
@property(atomic, strong) NSMutableSet<NSArray *> *spvRequest;
@property(nonatomic, weak) BTBlock *tipWithoutCheckpointSource;
// Keep a retry behind an interrupted first write, including its checkpoint record.
@property(nonatomic, strong) dispatch_queue_t pendingSeedQueue;

@end

@implementation BlockUtil

static BlockUtil *blockUtil;

+ (BlockUtil *)instance {
    @synchronized (self) {
        if (blockUtil == nil) {
            blockUtil = [[self alloc] init];
            [NSNotificationCenter.defaultCenter addObserver:blockUtil selector:@selector(checkInitialHeight:)
                                                      name:BTPeerManagerCheckSPVHeightNotification object:nil];
        }
    }
    return blockUtil;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        self.blockChain = [BTBlockChain instance];
    }
    return self;
}

static NSData *headerHash(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] != 64) return nil;
    NSData *data = [value hexToData];
    return data.length == 32 ? data.reverse : nil;
}

+ (BTBlock *)blockFromResponse:(NSDictionary *)dict source:(SPVBlockSource)source {
    if (![dict isKindOfClass:NSDictionary.class]) return nil;
    BOOL mempool = source == SPVBlockSourceMempool;
    NSData *prev = headerHash(dict[mempool ? @"previousblockhash" : @"prev_block"]);
    NSData *root = headerHash(dict[mempool ? @"merkle_root" : @"mrkl_root"]);
    if (!prev || !root) return nil;
    NSString *heightKey = source == SPVBlockSourceBither ? @"block_no" : @"height";
    NSString *versionKey = mempool ? @"version" : @"ver";
    NSString *timeKey = mempool ? @"timestamp" : @"time";
    for (NSString *key in @[heightKey, versionKey, timeKey, @"bits", @"nonce"]) {
        NSNumber *value = dict[key];
        if (![value isKindOfClass:NSNumber.class] || ![value isEqual:@(value.unsignedIntValue)]) return nil;
    }

    uint32_t height = [dict[heightKey] unsignedIntValue];
    BTBlock *block = [[BTBlock alloc] initWithVersion:[dict[versionKey] unsignedIntValue] prevBlock:prev
            merkleRoot:root timestamp:[dict[timeKey] unsignedIntValue] target:[dict[@"bits"] unsignedIntValue]
            nonce:[dict[@"nonce"] unsignedIntValue] height:height];
    id hash = dict[mempool ? @"id" : @"hash"];
    if ((mempool || hash) && ![block.blockHash isEqual:headerHash(hash)]) return nil;
    return [BTBlockChain isValidSPVBlock:block] ? block : nil;
}

+ (BTBlock *)formatBlcok:(NSDictionary *)dict {
    return [self blockFromResponse:dict source:SPVBlockSourceBither];
}

+ (BTBlock *)formatBlcokChainBlock:(NSDictionary *)dict {
    return [self blockFromResponse:dict source:SPVBlockSourceBlockchain];
}

- (void)syncSpvBlock {
    [self syncSpvBlockAfterPeerReset:NO];
}

static BOOL walletHasOnlyPendingAddresses(BTAddressManager *manager, BOOL pendingHD) {
    if (!manager.isReady) return NO;
    NSArray *addresses = manager.allAddresses;
    for (BTAddress *address in addresses) {
        if (address.isSyncComplete) return NO;
    }
    // allSyncComplete queries SQLite for HD accounts. Use the worker's result instead.
    if (manager.hdAccountHot || manager.hdAccountMonitored) return addresses.count || pendingHD;
    return !manager.allSyncComplete;
}

static BOOL walletHasNoHistory(BTHDAccount *hot, BTHDAccount *monitored) {
    // A backup can retain transactions or a synced HD path even while every account
    // needs a refresh. Only reset the flag if the database confirms both are absent.
    __block BOOL empty = NO;
    [[[BTDatabaseManager instance] getTxDbQueue] inDatabase:^(FMDatabase *db) {
        empty = [db boolForQuery:@"select not exists (select 1 from txs)"];
        if (empty && (hot || monitored)) {
            empty = [db boolForQuery:@"select not exists (select 1 from hd_account_addresses "
                                      "where hd_account_id in (?,?) and is_synced=1)",
                     hot ? @(hot.getHDAccountId) : NSNull.null,
                     monitored ? @(monitored.getHDAccountId) : NSNull.null];
        }
    }];
    return empty;
}

- (void)syncSpvBlockAfterPeerReset:(BOOL)reset {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self syncSpvBlockAfterPeerReset:reset]; });
        return;
    }
    if (self.syncSpvFinish) {
        if ([self.delegate respondsToSelector:@selector(success)]) [self.delegate success];
        return;
    }
    if ([PeerUtil instance].explicitlyStopped) return;
    // Changing P2P nodes only invalidates a pending proof of an existing wallet.
    if (self.spvRequest && (!reset || !self.blockChain.lastBlock)) return;
    self.tipWithoutCheckpointSource = nil;
    NSMutableSet *request = [NSMutableSet set];
    self.spvRequest = request;
    // Older wallets can have a tip without a checkpoint. Read SQLite once per request.
    if ([[UserDefaultsUtil instance] getDownloadSpvFinish] || self.pendingSeedQueue) {
        [self loadStoredBlocksForRequest:request];
        return;
    }
    // Let the mode-selection screen finish installing its delegate before reporting the result.
    dispatch_async(dispatch_get_main_queue(), ^{ [self continueSPVRequest:request]; });
}

- (void)loadStoredBlocksForRequest:(NSMutableSet *)request {
    BTBlockChain *chain = self.blockChain;
    BTBlock *tip = chain.lastBlock;
    FMDatabaseQueue *queue = [[BTDatabaseManager instance] getTxDbQueue];
    dispatch_queue_t pendingSave = self.pendingSeedQueue;
    dispatch_async(pendingSave ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (request != self.spvRequest) return;
        BTBlockProvider *provider = [BTBlockProvider instance];
        BOOL reportsErrors = [provider respondsToSelector:@selector(getSPVBlockForHeight:readFailed:)];
        __block BOOL empty = NO;
        __block BOOL failed = NO;
        // Older pods cannot distinguish a locked table from an absent boundary.
        if (!tip || !reportsErrors) {
            failed = YES;
            [queue inDatabase:^(FMDatabase *db) {
                FMResultSet *rows = [db executeQuery:@"select not exists (select 1 from blocks)"];
                if ([rows next]) {
                    empty = [rows boolForColumnIndex:0];
                    failed = NO;
                }
                [rows close];
            }];
        }
        if (request != self.spvRequest) return;
        // BTBlockChain reads through this same serial queue, so construct it outside inDatabase:.
        BOOL reload = !tip && !failed && !empty && [chain respondsToSelector:@selector(restoreMissingTipFromChain:)];
        BTBlockChain *stored = reload ? [BTBlockChain new] : nil;
        if (reload && !stored.lastBlock) failed = YES;
#if !BITCOIN_TESTNET
        BTBlock *localTip = tip ?: stored.lastBlock;
        BTBlock *boundary = nil;
        if (!pendingSave && !failed && localTip && !stored.spvCheckpoint) {
            boundary = reportsErrors ? [provider getSPVBlockForHeight:localTip.blockNo readFailed:&failed]
                                     : [provider getSPVBlockForHeight:localTip.blockNo];
        }
#endif
        dispatch_async(dispatch_get_main_queue(), ^{
            if (failed || chain != self.blockChain || (tip && tip != chain.lastBlock)) {
                // Preserve initialization and the usual Wi-Fi retry if the wallet is already open.
                if ([self canContinueSPVRequest:request]) [self reportSPVInitialization:NO];
                return;
            }
            if (![self isCurrentSPVRequest:request]) return;
            BOOL hasTip = tip || (stored && [chain restoreMissingTipFromChain:stored]);
            if (!hasTip || pendingSave) {
                // As on relaunch, verify a committed seed before setting the download flag.
                self.pendingSeedQueue = nil;
                [self continueSPVRequest:request];
                return;
            }
#if !BITCOIN_TESTNET
            if (!chain.spvCheckpoint && ![chain useSPVCheckpoint:boundary]) {
                // The launch screen checked canOpenHotWallet before this tip was readable.
                // Allow viewing on a restricted network without reporting peer sync as ready.
                if (!tip && self.shouldDeferSPVRestore && [[UserDefaultsUtil instance] getDownloadSpvFinish] &&
                        [self.delegate respondsToSelector:@selector(success)]) {
                    self.spvRequest = nil;
                    [[PeerUtil instance] waitForSPVRestoreNetwork];
                    [self.delegate success];
                } else {
                    [self continueSPVRequest:request];
                }
                return;
            }
#endif
            [self reportSPVInitialization:YES];
        });
    });
}

- (void)continueSPVRequest:(NSMutableSet *)request {
    if (![self canContinueSPVRequest:request]) return;
    BTBlockChain *chain = self.blockChain;
    BTBlock *tip = chain.lastBlock;
    BTBlock *checkpoint = chain.spvCheckpoint;
#if BITCOIN_TESTNET
    if (tip) {
        [self downloadFromSource:SPVBlockSourceBither request:request];
        return;
    }
#else
    if (tip && (!checkpoint || tip.blockNo != checkpoint.blockNo)) {
        [self restoreFromTip:tip checkpoint:checkpoint source:SPVBlockSourceMempool];
        return;
    }
#endif
    // An older checkpoint lacks a restore marker. A pending import alone cannot
    // invalidate transaction sync for addresses already in the wallet.
    BOOL interruptedSeed = [tip.blockHash isEqual:checkpoint.blockHash] &&
            ![[UserDefaultsUtil instance] getDownloadSpvFinish] &&
            !([chain respondsToSelector:@selector(restoredAtCheckpoint)] && chain.restoredAtCheckpoint);
    BOOL checkHistory = (!tip || interruptedSeed) &&
            [NSUserDefaults.standardUserDefaults boolForKey:BITHERI_DONE_SYNC_FROM_SPV];
    BTAddressManager *wallet = checkHistory ? [BTAddressManager instance] : nil;
    BOOL ready = wallet.isReady;
    if (!tip && !ready) {
        [self downloadInitialBlockForRequest:request];
        return;
    }
    BTHDAccount *hot = wallet.hdAccountHot, *monitored = wallet.hdAccountMonitored;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (request != self.spvRequest) return;
        // The checkpoint was already committed. Verify it without trying to insert it again.
        BOOL valid = YES, inspectWallet = ready;
        if (tip) {
            BTBlock *stored = [[BTBlockProvider instance] getMainChainBlock:checkpoint.blockHash];
            valid = [BTBlockChain isValidSPVBlock:checkpoint] && stored.blockNo == checkpoint.blockNo &&
                    [stored.toDataWithHash isEqual:checkpoint.toDataWithHash];
            if (valid && inspectWallet) {
                int count = chain.getBlockCount;
                valid = count > 0; // A failed count cannot establish a single interrupted seed.
                inspectWallet = count == 1;
            }
        }
        BOOL noHistory = valid && inspectWallet && request == self.spvRequest && walletHasNoHistory(hot, monitored);
        BOOL pendingHD = noHistory && ((hot && !hot.isSyncComplete) || (monitored && !monitored.isSyncComplete));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self canContinueSPVRequest:request]) return;
            if (!valid || chain != self.blockChain || tip != chain.lastBlock || checkpoint != chain.spvCheckpoint) {
                [self reportSPVInitialization:NO];
                return;
            }
            if (noHistory && hot == wallet.hdAccountHot && monitored == wallet.hdAccountMonitored &&
                walletHasOnlyPendingAddresses(wallet, pendingHD)) {
                [NSUserDefaults.standardUserDefaults setBool:NO forKey:BITHERI_DONE_SYNC_FROM_SPV];
            }
            if (tip) [self finishSPVInitialization:YES];
            else [self downloadInitialBlockForRequest:request];
        });
    });
}

- (void)downloadInitialBlockForRequest:(NSMutableSet *)request {
    [[UserDefaultsUtil instance] setDownloadSpvFinish:NO];
#if BITCOIN_TESTNET
    [self downloadFromSource:SPVBlockSourceBither request:request];
#else
    [self downloadFromSource:SPVBlockSourceMempool request:request];
#endif
}

- (void)checkInitialHeight:(NSNotification *)notification {
    [self verifyCheckpoint:notification.userInfo[@"checkpoint"] manager:notification.object source:SPVBlockSourceMempool];
}

- (BOOL)canVerifyCheckpoint:(BTBlock *)candidate manager:(BTPeerManager *)manager {
    return candidate && manager.running && manager.pendingHeightCheck == candidate && [BTSettings instance].getAppMode == HOT &&
            (![[UserDefaultsUtil instance] getSyncBlockOnlyWifi] || [NetworkUtil isEnableWIFI]);
}

- (void)verifyCheckpoint:(BTBlock *)candidate manager:(BTPeerManager *)manager source:(SPVBlockSource)source {
    if (![self canVerifyCheckpoint:candidate manager:manager]) return;
    [[BitherApi instance] getSpvBlockFromSource:source height:candidate.blockNo completion:^(NSDictionary *dict) {
        if (![self canVerifyCheckpoint:candidate manager:manager]) return;
        BTBlock *block = [BlockUtil blockFromResponse:dict source:source];
        BOOL sameHeight = candidate.blockNo == self.blockChain.spvCheckpoint.blockNo;
        BOOL sameHash = [block.blockHash isEqual:candidate.blockHash];
        if (block.blockNo == candidate.blockNo && !sameHeight && sameHash) {
            [manager confirmInitialBlock:candidate forHeightCheck:candidate];
            return;
        }
        if (block.blockNo == candidate.blockNo && sameHeight && !sameHash) {
            // The replacement must also be on the peer's chain before changing SQLite.
            block.isMain = YES;
            [manager verifyRestoredTip:block checkpoint:block completion:^(BOOL verified) {
                if (![self canVerifyCheckpoint:candidate manager:manager]) return;
                if (verified) [manager confirmInitialBlock:block forHeightCheck:candidate];
                else if (source < SPVBlockSourceBlockchain)
                    [self verifyCheckpoint:candidate manager:manager source:source + 1];
            }];
        } else if (source < SPVBlockSourceBlockchain) {
            [self verifyCheckpoint:candidate manager:manager source:source + 1];
        }
    }];
}

- (void)downloadFromSource:(SPVBlockSource)source request:(NSMutableSet *)request {
    [[BitherApi instance] getSpvBlockFromSource:source height:0 shouldContinue:^BOOL{
        return [self canContinueSPVRequest:request];
    } completion:^(NSDictionary *dict) {
        if (![self canContinueSPVRequest:request]) return;
        BTBlock *block = [BlockUtil blockFromResponse:dict source:source];
#if !BITCOIN_TESTNET
        BTBlock *tip = self.blockChain.lastBlock;
        if (block && tip) {
            NSArray *key = @[@(block.blockNo), block.blockHash];
            if (![request containsObject:key]) {
                [request addObject:key];
                [self restoreFromTip:tip checkpoint:block source:source];
                return;
            }
            block = nil;
        }
        // Only an initialized wallet with a readable tip may open if no source
        // supplied a candidate. A rejected peer proof is a different failure.
        if (!block && source == SPVBlockSourceBlockchain && !request.count &&
            [BTSettings instance].getAppMode == HOT && tip.blockNo > 0 && tip.blockNo < BLOCK_UNKNOWN_HEIGHT &&
            tip.isMain && !self.blockChain.spvCheckpoint && [[UserDefaultsUtil instance] getDownloadSpvFinish] &&
            tip.blockPrev.length == 32 && tip.blockRoot.length == 32 &&
            [tip.toDataWithHash.SHA256_2 isEqual:tip.blockHash] && tip.valid) {
            self.tipWithoutCheckpointSource = tip;
            [[PeerUtil instance] waitForSPVRestoreNetwork];
        }
#endif
        if (!block && source < SPVBlockSourceBlockchain) {
            [self downloadFromSource:source + 1 request:request];
        } else if (!block) {
            [self finishSPVInitialization:NO];
        } else {
            [self finishDownloadingBlock:block request:request];
        }
    }];
}

- (BOOL)shouldDeferSPVRestore {
    BTBlock *tip = self.blockChain.lastBlock;
    BTBlock *checkpoint = self.blockChain.spvCheckpoint;
    // An already stored seed can finish locally without starting a network proof.
    if (tip && checkpoint && checkpoint.blockNo == tip.blockNo) return NO;
    UserDefaultsUtil *defaults = [UserDefaultsUtil instance];
    return [BTSettings instance].getAppMode == HOT &&
            ![NetworkUtil isEnableWIFI] && (defaults.getSyncBlockOnlyWifi || ![NetworkUtil isEnable3G]);
}

- (BOOL)canOpenHotWallet {
    return self.syncSpvFinish || self.checkpointSourcesUnavailable ||
            (self.blockChain.lastBlock && [[UserDefaultsUtil instance] getDownloadSpvFinish] && self.shouldDeferSPVRestore);
}

- (BOOL)checkpointSourcesUnavailable {
    BTBlock *tip = self.tipWithoutCheckpointSource;
    return tip && tip == self.blockChain.lastBlock && !self.blockChain.spvCheckpoint &&
            [BTSettings instance].getAppMode == HOT && [[UserDefaultsUtil instance] getDownloadSpvFinish];
}

- (BOOL)interruptSPVRestore {
    if (!self.spvRequest) return NO;
    self.spvRequest = nil;
    return YES;
}

- (BOOL)isCurrentSPVRequest:(NSMutableSet *)request {
    if (!request || request != self.spvRequest) return NO;
    if ([BTSettings instance].getAppMode == COLD || [PeerUtil instance].explicitlyStopped) {
        [self cancelSPVInitialization];
        return NO;
    }
    return YES;
}

- (BOOL)canContinueSPVRequest:(NSMutableSet *)request {
    if (![self isCurrentSPVRequest:request]) return NO;
    if (self.shouldDeferSPVRestore) {
        // Keep the pre-upgrade download flag. Peers still require a verified checkpoint.
        self.spvRequest = nil;
        [[PeerUtil instance] waitForSPVRestoreNetwork];
        // If connectivity changed after the launch decision, keep the visible retry button usable.
        if ([self.delegate respondsToSelector:@selector(error)]) [self.delegate error];
        return NO;
    }
    return YES;
}

- (void)restoreFromTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint source:(SPVBlockSource)source {
    NSMutableSet *request = self.spvRequest;
    if (!request) return;
    if ([BTSettings instance].getAppMode != HOT) {
        [self finishSPVInitialization:NO];
        return;
    }
    if (!checkpoint) {
        // An interrupted upgrade must retain the old flag until the proof has a result.
        [self downloadFromSource:source request:request];
        return;
    }
    uint32_t height = tip.blockNo;
    NSData *hash = tip.blockHash;
    BTBlockChain *chain = self.blockChain;
    [[BTPeerManager instance] verifyRestoredTip:tip checkpoint:checkpoint completion:^(BOOL verified) {
        if (![self canContinueSPVRequest:request]) return;
        // The peer completion runs on main. Finish both SQLite reads before
        // applying the proof, outside the chain lock and the database queue.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (request != self.spvRequest) return;
            BTBlockProvider *provider = [BTBlockProvider instance];
            BTBlock *stored = [provider getLastBlock];
            if (request != self.spvRequest) return;
            BOOL matches = stored.isMain && stored.blockNo == height && [stored.blockHash isEqual:hash] &&
                    stored.blockPrev.length == 32 && stored.blockRoot.length == 32 &&
                    [stored.toDataWithHash.SHA256_2 isEqual:hash];
            BOOL localBoundary = verified && matches && height > checkpoint.blockNo &&
                    height - checkpoint.blockNo < 2 * BLOCK_DIFFICULTY_INTERVAL &&
                    [provider getMainChainBlock:checkpoint.blockHash] != nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self canContinueSPVRequest:request]) return;
                if ([BTSettings instance].getAppMode != HOT) {
                    [self cancelSPVInitialization];
                    return;
                }
                BTBlock *current = chain.lastBlock;
                if (!matches || chain != self.blockChain || current != tip ||
                    current.blockNo != height || ![current.blockHash isEqual:hash]) {
                    [self reportSPVInitialization:NO];
                    return;
                }
                if (!verified && !chain.spvCheckpoint && source < SPVBlockSourceBlockchain) {
                    [self restoreFromTip:tip checkpoint:nil source:source + 1];
                    return;
                }
                BOOL saved = NO;
                if (verified) {
                    saved = !localBoundary && [chain respondsToSelector:@selector(useSPVCheckpoint:forVerifiedTip:)]
                            ? [chain useSPVCheckpoint:checkpoint forVerifiedTip:stored]
                            : [chain useSPVCheckpoint:checkpoint];
                }
                [self finishSPVInitialization:saved];
            });
        });
    }];
}

- (void)finishDownloadingBlock:(BTBlock *)block request:(NSMutableSet *)request {
    BTBlockChain *chain = self.blockChain;
    // Keep the existing testnet tip and older pods without a restore API on their original path.
    if (chain.lastBlock || ![chain respondsToSelector:@selector(restoreMissingTipFromChain:)]) {
        [self finishSPVInitialization:[chain addSPVBlock:block]];
        return;
    }
    self.pendingSeedQueue = dispatch_queue_create("net.bither.spv.initialBlock",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_async(self.pendingSeedQueue, ^{
        if (request != self.spvRequest) return;
        // addSPVBlock: also changes the tip. Keep it private until the write has succeeded.
        BTBlockChain *stored = [BTBlockChain new];
        if (request != self.spvRequest) return;
        // A stopped request may have committed a valid seed just before the API moved to a new boundary.
        BOOL committed = stored.lastBlock.blockNo == stored.spvCheckpoint.blockNo &&
                [stored.lastBlock.blockHash isEqual:stored.spvCheckpoint.blockHash];
        BOOL saved = committed || [stored addSPVBlock:block];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self isCurrentSPVRequest:request]) return;
            self.pendingSeedQueue = nil;
            if (chain != self.blockChain || chain.lastBlock) {
                [self reportSPVInitialization:NO];
                return;
            }
            [self finishSPVInitialization:saved && [chain restoreMissingTipFromChain:stored]];
        });
    });
}

- (void)cancelSPVInitialization {
    self.spvRequest = nil;
    [[PeerUtil instance] spvInitializationFinished:NO];
}

- (void)finishSPVInitialization:(BOOL)saved {
    // A failed checkpoint lookup must not revoke access to a previously initialized wallet.
    // syncSpvFinish still requires a verified checkpoint before peers can start.
    if (saved || !self.blockChain.lastBlock || self.blockChain.spvCheckpoint) {
        [[UserDefaultsUtil instance] setDownloadSpvFinish:saved];
    }
    [self reportSPVInitialization:saved];
}

- (void)reportSPVInitialization:(BOOL)saved {
    self.spvRequest = nil;
    if (saved && [self.delegate respondsToSelector:@selector(success)]) {
        [self.delegate success];
    } else if (!saved && [self.delegate respondsToSelector:@selector(error)]) {
        [self.delegate error];
    } else if ([BTSettings instance].getAppMode == HOT) {
        [[PeerUtil instance] spvInitializationFinished:saved];
    }
}

- (BOOL)syncSpvFinish {
    if (![[UserDefaultsUtil instance] getDownloadSpvFinish] || !self.blockChain.lastBlock) return NO;
#if !BITCOIN_TESTNET
    if (!self.blockChain.spvCheckpoint) return NO;
#endif
    return YES;
}

@end

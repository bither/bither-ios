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
#import "NetworkUtil.h"
#import "PeerUtil.h"

// This is the same persisted flag read by BTPeerManager.doneSyncFromSPV.
extern NSString *const BITHERI_DONE_SYNC_FROM_SPV;

@interface BlockUtil ()

@property(nonatomic, strong) BTBlockChain *blockChain;
// A new set invalidates stale callbacks and tracks the checkpoints tried during this recovery.
@property(nonatomic, strong) NSMutableSet<NSArray *> *spvRequest;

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

- (void)syncSpvBlockAfterPeerReset:(BOOL)reset {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self syncSpvBlockAfterPeerReset:reset]; });
        return;
    }
    if (self.syncSpvFinish) {
        if ([self.delegate respondsToSelector:@selector(success)]) [self.delegate success];
        return;
    }
    // Changing P2P nodes only invalidates a pending proof of an existing wallet.
    if (self.spvRequest && (!reset || !self.blockChain.lastBlock)) return;
    NSMutableSet *request = [NSMutableSet set];
    self.spvRequest = request;
    // Let the mode-selection screen finish installing its delegate before reporting the result.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (request != self.spvRequest) return;
        if ([BTSettings instance].getAppMode == COLD) {
            [self cancelSPVInitialization];
            return;
        }
        BTBlock *tip = self.blockChain.lastBlock;
        BTBlock *checkpoint = self.blockChain.spvCheckpoint;
        BOOL atCheckpointHeight = checkpoint && tip.blockNo == checkpoint.blockNo;
        // A failed restore also clears the download flag. Only a fresh start or an
        // interrupted initial checkpoint save should switch back to headers only.
        BOOL interruptedSeed = atCheckpointHeight && [tip.blockHash isEqual:checkpoint.blockHash] &&
                ![[UserDefaultsUtil instance] getDownloadSpvFinish] && self.blockChain.getBlockCount == 1;
        if (!tip || interruptedSeed) {
            [NSUserDefaults.standardUserDefaults setBool:NO forKey:BITHERI_DONE_SYNC_FROM_SPV];
            [[UserDefaultsUtil instance] setDownloadSpvFinish:NO];
        }
#if BITCOIN_TESTNET
        [self downloadFromSource:SPVBlockSourceBither request:request];
#else
        if (!tip) {
            [self downloadFromSource:SPVBlockSourceMempool request:request];
        } else if (atCheckpointHeight) {
            [self finishDownloadingBlock:checkpoint];
        } else {
            [self restoreFromTip:tip checkpoint:checkpoint source:SPVBlockSourceMempool];
        }
#endif
    });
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
    [[BitherApi instance] getSpvBlockFromSource:source height:0 completion:^(NSDictionary *dict) {
        if (request != self.spvRequest) return;
        if ([BTSettings instance].getAppMode == COLD) {
            [self cancelSPVInitialization];
            return;
        }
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
#endif
        if (!block && source < SPVBlockSourceBlockchain) {
            [self downloadFromSource:source + 1 request:request];
        } else {
            [self finishDownloadingBlock:block];
        }
    }];
}

- (void)restoreFromTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint source:(SPVBlockSource)source {
    if ([BTSettings instance].getAppMode != HOT ||
        ([[UserDefaultsUtil instance] getSyncBlockOnlyWifi] && ![NetworkUtil isEnableWIFI])) {
        [self finishSPVInitialization:NO];
        return;
    }
    if (!checkpoint) {
        // A backup without its checkpoint must prove its existing tip against a fresh API boundary.
        [[UserDefaultsUtil instance] setDownloadSpvFinish:NO];
        [self downloadFromSource:source request:self.spvRequest];
        return;
    }
    uint32_t height = tip.blockNo;
    NSData *hash = tip.blockHash;
    NSMutableSet *request = self.spvRequest;
    [[BTPeerManager instance] verifyRestoredTip:tip checkpoint:checkpoint completion:^(BOOL verified) {
        if (request != self.spvRequest) return;
        if ([BTSettings instance].getAppMode != HOT) {
            [self cancelSPVInitialization];
            return;
        }
        BTBlock *stored = [[BTBlockProvider instance] getLastBlock];
        BTBlock *current = self.blockChain.lastBlock;
        BOOL unchanged = stored.isMain && stored.blockNo == height && current.blockNo == height &&
                [current.blockHash isEqual:hash] && [stored.blockHash isEqual:hash] &&
                [stored.toDataWithHash.SHA256_2 isEqual:hash];
        if (!verified && unchanged && !self.blockChain.spvCheckpoint && source < SPVBlockSourceBlockchain) {
            [self restoreFromTip:tip checkpoint:nil source:source + 1];
            return;
        }
        // Persist the candidate only after a peer proves the exact, unchanged SQLite tip.
        [self finishSPVInitialization:verified && unchanged && [self.blockChain useSPVCheckpoint:checkpoint]];
    }];
}

- (void)finishDownloadingBlock:(BTBlock *)block {
    [self finishSPVInitialization:[self.blockChain addSPVBlock:block]];
}

- (void)cancelSPVInitialization {
    self.spvRequest = nil;
    [[PeerUtil instance] spvInitializationFinished:NO];
}

- (void)finishSPVInitialization:(BOOL)saved {
    [[UserDefaultsUtil instance] setDownloadSpvFinish:saved];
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
    // Previously initialized wallets may predate the separate checkpoint record.
    if (!self.blockChain.spvCheckpoint) {
        BTBlock *boundary = [[BTBlockProvider instance] getSPVBlockForHeight:self.blockChain.lastBlock.blockNo];
        return [self.blockChain useSPVCheckpoint:boundary];
    }
#endif
    return YES;
}

@end

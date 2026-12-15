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
#import "NSDictionary+Fromat.h"
#import "BTBlockChain.h"
#import "BitherSetting.h"
#import "BitherApi.h"
#import "BTPeerManager.h"
#import "BTBlockProvider.h"
#import "NetworkUtil.h"
#import "PeerUtil.h"


#define VER  @"ver"
#define PREV_BLOCK  @"prev_block"
#define MRKL_ROOT  @"mrkl_root"
#define TIME  @"time"
#define BITS  @"bits"
#define NONCE  @"nonce"
#define BLOCK_NO  @"block_no"
#define HEIGHT @"height"
@interface BlockUtil ()

@property(nonatomic, strong) BTBlockChain *blockChain;
@property(nonatomic, strong) NSObject *spvRequest;

@end

@implementation BlockUtil

static BlockUtil *blockUtil;

+ (BlockUtil *)instance {
    @synchronized (self) {
        if (blockUtil == nil) {
            blockUtil = [[self alloc] init];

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

+ (BTBlock *)formatBlcok:(NSDictionary *)dict {
    uint32_t ver = [dict getIntFromDict:VER andDefault:1];
    NSData *pevBlock = [[[dict getStringFromDict:PREV_BLOCK] hexToData] reverse];
    NSLog(@"pevBlock : %s", [[NSString hexWithData:pevBlock] UTF8String]);
    NSData *mrklRoot = [[[dict getStringFromDict:MRKL_ROOT] hexToData] reverse];
    NSLog(@"mrklRoot : %s", [[NSString hexWithData:mrklRoot] UTF8String]);
    uint32_t time = [dict getIntFromDict:TIME];
    uint32_t bits = [dict getIntFromDict:BITS];
    uint32_t nonce = [dict getIntFromDict:NONCE];
    int blockNo = [dict getIntFromDict:BLOCK_NO];
    BTBlock *block = [[BTBlock alloc] initWithVersion:ver prevBlock:pevBlock merkleRoot:mrklRoot timestamp:time target:bits nonce:nonce height:blockNo];
    return block;

}

+ (BTBlock *)formatBlcokChainBlock:(NSDictionary *)dict {
    uint32_t ver = [dict getIntFromDict:VER andDefault:1];
    NSData *pevBlock = [[[dict getStringFromDict:PREV_BLOCK] hexToData] reverse];
    NSLog(@"pevBlock : %s", [[NSString hexWithData:pevBlock] UTF8String]);
    NSData *mrklRoot = [[[dict getStringFromDict:MRKL_ROOT] hexToData] reverse];
    NSLog(@"mrklRoot : %s", [[NSString hexWithData:mrklRoot] UTF8String]);
    uint32_t time = [dict getIntFromDict:TIME];
    uint32_t bits = [dict getIntFromDict:BITS];
    uint32_t nonce = [dict getIntFromDict:NONCE];
    int blockNo = [dict getIntFromDict:HEIGHT];
    BTBlock *block = [[BTBlock alloc] initWithVersion:ver prevBlock:pevBlock merkleRoot:mrklRoot timestamp:time target:bits nonce:nonce height:blockNo];
    return block;
}

+ (BTBlock *)formatBtcComBlock:(NSDictionary *)dict {
    uint32_t ver = [dict getIntFromDict:@"version" andDefault:1];
    NSData *pevBlock = [[[dict getStringFromDict:@"prev_block_hash"] hexToData] reverse];
    NSLog(@"pevBlock : %s", [[NSString hexWithData:pevBlock] UTF8String]);
    NSData *mrklRoot = [[[dict getStringFromDict:MRKL_ROOT] hexToData] reverse];
    NSLog(@"mrklRoot : %s", [[NSString hexWithData:mrklRoot] UTF8String]);
    uint32_t time = [dict getIntFromDict:@"timestamp"];
    uint32_t bits = [dict getIntFromDict:BITS];
    uint32_t nonce = [dict getIntFromDict:NONCE];
    int blockNo = [dict getIntFromDict:HEIGHT];
    BTBlock *block = [[BTBlock alloc] initWithVersion:ver prevBlock:pevBlock merkleRoot:mrklRoot timestamp:time target:bits nonce:nonce height:blockNo];
    return block;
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
#if BITCOIN_TESTNET
    reset = NO; // The testnet seed request uses HTTP and is independent of peer selection.
#endif
    if (self.spvRequest && !reset) return;
    NSObject *request = [NSObject new];
    self.spvRequest = request;
#if BITCOIN_TESTNET
    [[BitherApi instance] getSpvBlock:^(NSDictionary *dict) {
        [self finishDownloadingBlock:[BlockUtil formatBlcok:dict]];
    } andErrorCallBack:^(NSError *error) {
        [[BitherApi instance] getSpvBlockByBtcCom:^(NSDictionary *dict) {
            [self finishDownloadingBlock:[BlockUtil formatBtcComBlock:dict]];
        } andErrorCallBack:^(NSError *error) {
            [[BitherApi instance] getSpvBlockByBlockChain:^(NSDictionary *dict) {
                [self finishDownloadingBlock:[BlockUtil formatBlcokChainBlock:dict]];
            } andErrorCallBack:^(NSError *error) {
                [self finishDownloadingBlock:nil];
            }];
        }];
    }];
#else
    // Let the mode-selection screen finish installing its delegate before reporting the result.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (request != self.spvRequest) return;
        BTBlock *tip = self.blockChain.lastBlock;
        if (tip && tip.blockNo != BTC_HEADER_CHECKPOINT_HEIGHT) {
            [self restoreFromTip:tip];
        } else {
            [self finishDownloadingBlock:[BTBlock mainnetCheckpoint]];
        }
    });
#endif
}

- (void)restoreFromTip:(BTBlock *)tip {
    if ([BTSettings instance].getAppMode != HOT ||
        ([[UserDefaultsUtil instance] getSyncBlockOnlyWifi] && ![NetworkUtil isEnableWIFI])) {
        [self finishSPVInitialization:NO];
        return;
    }
    uint32_t height = tip.blockNo;
    NSData *hash = tip.blockHash;
    NSObject *request = self.spvRequest;
    [[BTPeerManager instance] verifyRestoredTip:tip completion:^(BOOL verified) {
        if (request != self.spvRequest) return;
        if ([BTSettings instance].getAppMode != HOT) {
            self.spvRequest = nil;
            return;
        }
        BTBlock *stored = verified ? [[BTBlockProvider instance] getLastBlock] : nil;
        BTBlock *current = self.blockChain.lastBlock;
        BOOL ready = stored.isMain && stored.blockNo == height && current.blockNo == height &&
                [current.blockHash isEqual:hash] && [stored.blockHash isEqual:hash] &&
                [stored.toDataWithHash.SHA256_2 isEqual:hash];
        [self finishSPVInitialization:ready];
    }];
}

- (void)finishDownloadingBlock:(BTBlock *)block {
    [self finishSPVInitialization:[self.blockChain addSPVBlock:block]];
}

- (void)finishSPVInitialization:(BOOL)saved {
    [[UserDefaultsUtil instance] setDownloadSpvFinish:saved];
    self.spvRequest = nil;
    if (saved) {
        if ([self.delegate respondsToSelector:@selector(success)]) [self.delegate success];
        else if ([BTSettings instance].getAppMode == HOT) [[PeerUtil instance] startPeer];
    } else if ([self.delegate respondsToSelector:@selector(error)]) {
        [self.delegate error];
    }
}

- (BOOL)syncSpvFinish {
    return [[UserDefaultsUtil instance] getDownloadSpvFinish] && self.blockChain.lastBlock != nil;
}

@end

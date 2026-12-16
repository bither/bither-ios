//
//  PeerUtil.m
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

#import "PeerUtil.h"
#import "TransactionsUtil.h"
#import "BTAddressManager.h"
#import "BitherApi.h"
#import "BTBlockChain.h"
#import "BTPeerManager.h"
#import "BlockUtil.h"
#import "AppDelegate.h"
#import "UserDefaultsUtil.h"

static BOOL isRunning = NO;
static PeerUtil *peerUtil;

@interface PeerUtil ()
@property(nonatomic) BOOL waitingForNetwork;
@property(nonatomic) BOOL observingInitialSync;
@property(atomic) BOOL explicitlyStopped;
@end

@implementation PeerUtil

+ (PeerUtil *)instance {
    @synchronized (self) {
        if (peerUtil == nil) {
            peerUtil = [[self alloc] init];
        }
    }
    return peerUtil;
}


- (void)clearPeerAndRestart {
    self.explicitlyStopped = NO;
    BTPeerManager *manager = [BTPeerManager instance];
    [manager clearPeers];
    BlockUtil *blocks = [BlockUtil instance];
    if (blocks.syncSpvFinish) [self connectPeer];
    else [blocks syncSpvBlockAfterPeerReset:YES];
}

- (void)startPeer {
    self.explicitlyStopped = NO;
    [self continuePeerStartup];
}

- (void)continuePeerStartup {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if (!self.explicitlyStopped && [[BTSettings instance] getAppMode] != COLD) {
            if ([[BlockUtil instance] syncSpvFinish]) {
                if ([[BTPeerManager instance] doneSyncFromSPV]) {
                    [self syncSpvFromBitcoinDone];
                } else {
                    [self connectPeer];
                }
            } else {
                [[BlockUtil instance] syncSpvBlock];
            }
        }
    });
}

- (void)syncSpvFromBitcoinDone {
    @synchronized (self) {
        if (self.explicitlyStopped) return;
        if (self.observingInitialSync) {
            [[NSNotificationCenter defaultCenter] removeObserver:self name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
            self.observingInitialSync = NO;
        }
    }
    if ([[BTPeerManager instance] connected]) {
        [[BTPeerManager instance] stop];
    }
    if ([[BTAddressManager instance] allSyncComplete]) {
        [self connectPeer];
        return;
    }
    // NSLog(@"get tx data from bither.net");
    if (!isRunning) {
        isRunning = YES;
        [TransactionsUtil syncWallet:^{
            isRunning = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:NULL];
            [self syncSpvFromBitcoinDone];
        }           andErrorCallBack:^(NSError *error) {
            isRunning = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:@"ERROR"];
        }           addressTxLoading:^(NSString *string) {
            [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:string];
        }];
    }
}

- (void)connectPeer {
    @synchronized (self) {
        // A queued start or wallet-sync callback may outlive its background fetch.
        if (self.explicitlyStopped) return;
        [self connectPeerOnNetwork:[Reachability reachabilityForInternetConnection].currentReachabilityStatus];
    }
}

- (void)connectPeerOnNetwork:(NetworkStatus)status {
    BTPeerManager *peerManager = [BTPeerManager instance];
    BOOL allowed = status == ReachableViaWiFi ||
            (status == ReachableViaWWAN && ![[UserDefaultsUtil instance] getSyncBlockOnlyWifi]);
    if (allowed && peerManager.connected) {
        self.waitingForNetwork = NO;
        return;
    }
    // Initial headers precede wallet sync, but use the same network policy.
    BOOL initialSync = !peerManager.doneSyncFromSPV;
    BOOL ready = [[BlockUtil instance] syncSpvFinish];
    self.waitingForNetwork = ready && !allowed;
    if (!ready || !allowed) {
        [peerManager stop];
    } else if (!initialSync && ![[BTAddressManager instance] allSyncComplete]) {
        // A manual reset may still need the wallet-sync step before peers can start.
        [peerManager stop];
        if (![TransactionsUtil getIsReloading]) [self continuePeerStartup];
    } else if (!peerManager.connected) {
        if (initialSync && !self.observingInitialSync) {
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(syncSpvFromBitcoinDone) name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
            self.observingInitialSync = YES;
        }
        [peerManager start];
    }
}

- (void)networkChanged:(NetworkStatus)status {
    @synchronized (self) {
        if ([BTSettings instance].getAppMode != HOT) return;
        BTPeerManager *manager = [BTPeerManager instance];
        // Import and transaction reload stop the manager explicitly. Only resume network pauses.
        if (!manager.running && !self.waitingForNetwork) return;
        [self connectPeerOnNetwork:status];
    }
}

- (void)stopPeer {
    @synchronized (self) {
        self.explicitlyStopped = YES;
        self.waitingForNetwork = NO;
        [[BTPeerManager instance] stop];
    }
}


@end

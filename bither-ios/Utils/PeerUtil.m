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

static PeerUtil *peerUtil;

@interface PeerUtil ()
@property(nonatomic) BOOL waitingForNetwork;
@property(nonatomic) BOOL observingInitialSync;
@property(atomic) BOOL explicitlyStopped;
@property(nonatomic) BOOL syncingWallet;
@property(nonatomic, copy) VoidBlock pendingSendCheck;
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

- (void)spvInitializationFinished:(BOOL)success {
    @synchronized (self) {
        if (!success || self.explicitlyStopped) {
            [self finishSendCheck];
        } else if (self.pendingSendCheck) {
            // Network permissions may have changed while fetching the checkpoint.
            [self connectPeer];
        } else {
            [self continuePeerStartup];
        }
    }
}

- (void)continuePeerStartup {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if (self.explicitlyStopped || [[BTSettings instance] getAppMode] == COLD) {
            [self finishSendCheck];
        } else if (![[BlockUtil instance] syncSpvFinish]) {
            [[BlockUtil instance] syncSpvBlock];
        } else if ([[BTPeerManager instance] doneSyncFromSPV]) {
            [self syncSpvFromBitcoinDone];
        } else {
            [self connectPeer];
        }
    });
}

- (void)syncSpvFromBitcoinDone {
    @synchronized (self) {
        if (self.explicitlyStopped || [BTSettings instance].getAppMode == COLD) {
            [self finishSendCheck];
            return;
        }
        if (self.observingInitialSync) {
            [[NSNotificationCenter defaultCenter] removeObserver:self name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
            self.observingInitialSync = NO;
        }
    }
    // Keep the verified connection usable while other addresses load. Refresh its
    // filter in place once the wallet has caught up, including newly derived paths.
    if ([[BTAddressManager instance] allSyncComplete]) {
        [self connectPeer];
        BTPeerManager *manager = [BTPeerManager instance];
        if (manager.connected) [manager refreshBloomFilterAndMempool];
        return;
    }
    @synchronized (self) {
        if (self.syncingWallet || self.explicitlyStopped) return;
        self.syncingWallet = YES;
    }
    [TransactionsUtil syncWallet:^{
        @synchronized (self) { self.syncingWallet = NO; }
        [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:nil];
        [self syncSpvFromBitcoinDone];
    } andErrorCallBack:^(NSError *error) {
        @synchronized (self) { self.syncingWallet = NO; }
        [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:@"ERROR"];
        [self finishSendCheck];
    } addressTxLoading:^(NSString *string) {
        [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:string];
    }];
}

- (void)connectPeer {
    @synchronized (self) {
        // A queued start or wallet-sync callback may outlive its background fetch.
        if (self.explicitlyStopped || [BTSettings instance].getAppMode == COLD) {
            [self finishSendCheck];
            return;
        }
        [self connectPeerOnNetwork:[Reachability reachabilityForInternetConnection].currentReachabilityStatus];
    }
}

- (void)ensurePeerConnectionWithCompletion:(VoidBlock)completion {
    @synchronized (self) {
        // A send attempt must not undo a deliberate stop or restart a live session.
        if (self.explicitlyStopped || [BTSettings instance].getAppMode != HOT || [BTPeerManager instance].connected) {
            dispatch_async(dispatch_get_main_queue(), completion);
            return;
        }
        BOOL pending = self.pendingSendCheck != nil;
        self.pendingSendCheck = completion;
        if (pending) return;
        [self connectPeer];
    }
}

- (void)finishSendCheck {
    @synchronized (self) {
        VoidBlock completion = self.pendingSendCheck;
        self.pendingSendCheck = nil;
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    }
}

- (void)connectPeerOnNetwork:(NetworkStatus)status {
    BTPeerManager *peerManager = [BTPeerManager instance];
    BOOL allowed = status == ReachableViaWiFi ||
            (status == ReachableViaWWAN && ![[UserDefaultsUtil instance] getSyncBlockOnlyWifi]);
    // A network change can arrive after the send callback, while discovery is still running.
    if (allowed && (peerManager.connected || peerManager.running)) {
        self.waitingForNetwork = NO;
        // start on a running manager retries discovery without tearing down handshakes.
        if (!peerManager.connected) [peerManager start];
        [self finishSendCheck];
        return;
    }
    // Initial headers precede wallet sync, but use the same network policy.
    BOOL initialSync = !peerManager.doneSyncFromSPV;
    BOOL ready = [[BlockUtil instance] syncSpvFinish];
    self.waitingForNetwork = ready && !allowed;
    if (!ready || !allowed) {
        [peerManager stop];
        if (allowed && self.pendingSendCheck) {
            [[BlockUtil instance] syncSpvBlock];
            return;
        }
    } else if (!initialSync && ![[BTAddressManager instance] allSyncComplete]) {
        // A manual reset may still need the wallet-sync step before peers can start.
        [peerManager stop];
        if (self.syncingWallet) return;
        if (![TransactionsUtil getIsReloading]) {
            [self continuePeerStartup];
            return;
        }
    } else if (!peerManager.connected) {
        if (initialSync && !self.observingInitialSync) {
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(syncSpvFromBitcoinDone) name:BTPeerManagerSyncFromSPVFinishedNotification object:nil];
            self.observingInitialSync = YES;
        }
        [peerManager start];
    }
    [self finishSendCheck];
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
        [self finishSendCheck];
    }
}


@end

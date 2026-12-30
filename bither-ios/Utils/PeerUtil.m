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
#import "BTDatabaseManager.h"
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
@property(atomic, readwrite) BOOL explicitlyStopped;
@property(nonatomic) BOOL stoppedAfterFetch;
@property(nonatomic) BOOL syncingWallet;
// The callbacks keep the token alive through retries. Dropping them allows ordinary starts again.
@property(nonatomic, weak) NSObject *transactionReload;
@property(nonatomic, weak) NSObject *lateReload;
@property(nonatomic, strong) NSObject *pendingHDCheck;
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


- (BOOL)preparePeerStartupAfterReload:(NSObject *)reload {
    @synchronized (self) {
        if (reload) {
            if (reload != self.transactionReload && reload != self.lateReload) return NO;
        } else if (self.transactionReload) return NO;
        self.transactionReload = nil;
        self.lateReload = nil;
        self.explicitlyStopped = NO;
        return YES;
    }
}

- (void)clearPeerAndRestart {
    if (![self preparePeerStartupAfterReload:nil]) return;
    BTPeerManager *manager = [BTPeerManager instance];
    [manager clearPeers];
    BlockUtil *blocks = [BlockUtil instance];
    if (blocks.syncSpvFinish) [self connectPeer];
    else [blocks syncSpvBlockAfterPeerReset:YES];
}

- (void)startPeer {
    if ([self preparePeerStartupAfterReload:nil]) [self continuePeerStartup];
}

- (void)waitForSPVRestoreNetwork {
    @synchronized (self) {
        if (!self.explicitlyStopped) self.waitingForNetwork = YES;
        [self finishSendCheck];
    }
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
        if (self.explicitlyStopped || [BTSettings instance].getAppMode == COLD || ![BlockUtil instance].syncSpvFinish) {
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
        [self connectPeerOnNetwork:[Reachability reachabilityForInternetConnection].currentReachabilityStatus
                        resumeOnly:NO walletSynced:nil];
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

- (void)checkHDWalletBeforeConnecting:(BTAddressManager *)wallet {
    NSObject *request = [NSObject new];
    self.pendingHDCheck = request;
    self.waitingForNetwork = YES;
    BTHDAccount *hot = wallet.hdAccountHot, *monitored = wallet.hdAccountMonitored;
    FMDatabaseQueue *queue = [[BTDatabaseManager instance] getTxDbQueue];
    // Reachability runs on main. Never wait for the transaction queue while holding PeerUtil.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block NSNumber *synced = nil;
        [queue inDatabase:^(FMDatabase *db) {
            FMResultSet *rows = [db executeQuery:@"select not exists (select 1 from hd_account_addresses "
                                 "where is_synced=0 and hd_account_id in (?,?))",
                                 hot ? @(hot.getHDAccountId) : NSNull.null,
                                 monitored ? @(monitored.getHDAccountId) : NSNull.null];
            if ([rows next]) synced = @([rows boolForColumnIndex:0]);
            [rows close];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (self) {
                if (request != self.pendingHDCheck) return;
                self.pendingHDCheck = nil;
                // A failed read is not evidence of completion. Allow the next network/start event to retry.
                if (!synced || !wallet.isReady || self.explicitlyStopped || [BTSettings instance].getAppMode != HOT ||
                    wallet.hdAccountHot != hot || wallet.hdAccountMonitored != monitored) {
                    [self finishSendCheck];
                    return;
                }
                for (BTAddress *address in wallet.allAddresses) {
                    if (!address.isSyncComplete) { synced = @NO; break; }
                }
                [self connectPeerOnNetwork:[Reachability reachabilityForInternetConnection].currentReachabilityStatus
                                resumeOnly:NO walletSynced:synced];
            }
        });
    });
}

- (void)connectPeerOnNetwork:(NetworkStatus)status resumeOnly:(BOOL)resumeOnly walletSynced:(NSNumber *)synced {
    self.pendingHDCheck = nil;
    BTPeerManager *peerManager = [BTPeerManager instance];
    BOOL allowed = status == ReachableViaWiFi ||
            (status == ReachableViaWWAN && ![[UserDefaultsUtil instance] getSyncBlockOnlyWifi]);
    // A foreground retry may already be proving the tip before the network notification arrives.
    if (!allowed && !self.explicitlyStopped && [[BlockUtil instance] interruptSPVRestore]) {
        self.waitingForNetwork = YES;
        // Cancel the independent proof before any further wallet/database checks.
        [peerManager stop];
        [self finishSendCheck];
        return;
    }
    // Import and transaction reload stop the manager explicitly. Only resume network pauses.
    if (resumeOnly && !peerManager.running && !self.waitingForNetwork) return;
    BOOL ready = [BlockUtil instance].syncSpvFinish;
    // A network change can arrive after the send callback, while discovery is still running.
    if (allowed && ready && (peerManager.connected || peerManager.running)) {
        self.waitingForNetwork = NO;
        // start on a running manager retries discovery without tearing down handshakes.
        if (!peerManager.connected) [peerManager start];
        [self finishSendCheck];
        return;
    }
    // Initial headers precede wallet sync, but use the same network policy.
    BOOL initialSync = !peerManager.doneSyncFromSPV;
    // Repeated offline notifications and send attempts must retain a paused restore.
    BOOL wasWaiting = self.waitingForNetwork;
    self.waitingForNetwork = (ready || wasWaiting) && !allowed;
    if (!ready || !allowed) {
        // An allowed send retry can share a proof already running before manager startup.
        if (!allowed || peerManager.running || peerManager.connected) [peerManager stop];
        if (allowed && (wasWaiting || self.pendingSendCheck)) {
            [[BlockUtil instance] syncSpvBlock];
            return;
        }
    } else if (!initialSync && !synced &&
               ([BTAddressManager instance].hasHDAccountHot || [BTAddressManager instance].hasHDAccountMonitored)) {
        [self checkHDWalletBeforeConnecting:[BTAddressManager instance]];
        return;
    } else if (!initialSync && !(synced ? synced.boolValue : [BTAddressManager instance].allSyncComplete)) {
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
        [self connectPeerOnNetwork:status resumeOnly:YES walletSynced:nil];
    }
}

- (void)stopPeer {
    [self stopPeerForFetch:NO];
}

- (VoidBlock)stopPeerForTransactionReload {
    NSObject *reload = [NSObject new];
    @synchronized (self) {
        if (self.transactionReload || ![BlockUtil instance].syncSpvFinish) return nil;
        self.transactionReload = reload;
        [self stopPeer];
    }
    return ^{
        if ([self preparePeerStartupAfterReload:reload]) [self continuePeerStartup];
    };
}

- (BOOL (^)(void))lateRestartForTransactionReload {
    NSObject *attempt = [NSObject new];
    @synchronized (self) {
        if (!self.transactionReload) return nil;
        // A retry supersedes the previous attempt, even when both share the same restart block.
        self.lateReload = attempt;
    }
    return ^BOOL{
        if (![self preparePeerStartupAfterReload:attempt]) return NO;
        [self continuePeerStartup];
        return YES;
    };
}

- (void)stopPeerAfterBackgroundFetch {
    [self stopPeerForFetch:YES];
}

- (void)stopPeerForFetch:(BOOL)fetch {
    @synchronized (self) {
        // A late fetch timeout must not turn an import or reload stop into a resumable one.
        if (!fetch || !self.explicitlyStopped) {
            self.stoppedAfterFetch = fetch;
            self.lateReload = nil;
        }
        self.explicitlyStopped = YES;
        self.pendingHDCheck = nil;
        self.waitingForNetwork = NO;
        [[BlockUtil instance] interruptSPVRestore];
        [[BTPeerManager instance] stop];
        [self finishSendCheck];
    }
}

- (void)resumeAfterBackgroundFetch {
    @synchronized (self) {
        if (!self.stoppedAfterFetch || !self.explicitlyStopped) return;
        self.stoppedAfterFetch = NO;
        self.explicitlyStopped = NO;
    }
    // The first scene may have already tried to start SPV while the fetch stop was active.
    BlockUtil *blocks = [BlockUtil instance];
    if (blocks.delegate) [blocks syncSpvBlock];
}

@end

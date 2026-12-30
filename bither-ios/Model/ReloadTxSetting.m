//
//  ReloadTxSetting.m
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


#import "ReloadTxSetting.h"
#import "DialogProgress.h"
#import "PeerUtil.h"
#import "BlockUtil.h"
#import "BTPeerManager.h"
#import "BTAddressManager.h"
#import "BTTxProvider.h"
#import "DialogAlert.h"
#import "UIBaseUtil.h"
#import "TransactionsUtil.h"
#import "BTHDAccountProvider.h"
#import "BTHDAccountAddressProvider.h"
#import "DialogCentered.h"
#import "DialogWithActions.h"
#import "UserDefaultsUtil.h"
#import "NetworkUtil.h"

static double reloadTime;
static Setting *reloadTxsSetting;

@interface BTPeerManager (Reload)
- (void)afterPendingPeerTasks:(dispatch_block_t)completion;
@end

@implementation ReloadTxSetting

- (void)showDialogPassword {
    DialogPassword *dialog = [[DialogPassword alloc] initWithDelegate:self];
    [dialog showInWindow:self.controller.view.window];
}

#pragma mark - reload data Prompt box
- (void)onPasswordEntered:(NSString *)password {
    [self doAction];
}
#pragma mark - from_bither Respond to events
- (void) doAction {
    DialogProgress *dialogProgrees = [[DialogProgress alloc] initWithMessage:NSLocalizedString(@"reload_tx_please_wait", nil)];
    dialogProgrees.touchOutSideToDismiss = NO;
    [dialogProgrees showInWindow:self.controller.view.window completion:^{
        [self reloadTx:dialogProgrees];        
    }];
}

#pragma mark - reload tx data from bither.net
- (void)reloadTx:(DialogProgress *)dialogProgrees {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        VoidBlock restartPeers = [[PeerUtil instance] stopPeerForTransactionReload];
        if (!restartPeers) {
            [dialogProgrees dismiss];
            return;
        }
        reloadTime = [[NSDate new] timeIntervalSince1970];
        BTPeerManager *manager = [BTPeerManager instance];
        // stop returns before the last block write and disconnect have finished.
        dispatch_block_t reload = ^{ [self reloadAfterStop:dialogProgrees restartPeers:restartPeers]; };
        if (manager.waitingTaskCount && [manager respondsToSelector:@selector(afterPendingPeerTasks:)]) {
            [manager afterPendingPeerTasks:reload];
        } else reload();
    });
}

- (void)reloadAfterStop:(DialogProgress *)dialogProgrees restartPeers:(VoidBlock)restartPeers {
    for (BTAddress *address in [[BTAddressManager instance] allAddresses]) {
        [address setIsSyncComplete:NO];
        [address updateSyncComplete];
    }
    [[BTTxProvider instance] clearAllTx];
    [[BTHDAccountAddressProvider instance] setSyncedAllNotComplete];
    [self syncWallet:dialogProgrees restartPeers:restartPeers];
}

- (void)syncWallet:(DialogProgress *)dialogProgrees restartPeers:(VoidBlock)restartPeers {
    // A failed page can retain both callbacks. Transfer ownership to the retry dialog only.
    __block VoidBlock pending = restartPeers;
    BOOL (^lateRestart)(void) = [[PeerUtil instance] lateRestartForTransactionReload];
    VoidBlock (^takeRestart)(void) = ^VoidBlock {
        @synchronized (self) {
            VoidBlock restart = pending;
            pending = nil;
            return restart;
        }
    };
    [TransactionsUtil syncWallet:^{
        // HD lookup can report an error before its fallback succeeds, even with no retry window.
        VoidBlock finish = takeRestart();
        if (!finish && (!lateRestart || !lateRestart())) return;
        [[NSNotificationCenter defaultCenter] postNotificationName:BTAddressTxLoadingNotification object:NULL];
        if (finish) finish();
        if (dialogProgrees) {
            [dialogProgrees dismiss];
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
        
        if ([self.controller respondsToSelector:@selector(showMsg:)]) {
            [self.controller performSelector:@selector(showMsg:) withObject:NSLocalizedString(@"Reload transactions data success", nil)];
        }

    }           andErrorCallBack:^(NSError *error) {
        [dialogProgrees dismissWithCompletion:^{
            VoidBlock retry = takeRestart();
            if (!retry) return;
            UIWindow *window = self.controller.viewIfLoaded.window;
            UIViewController *top = window.topViewController;
            if (!top) return;
            DialogAlert *dialogAlert = [[DialogAlert alloc] initWithConfirmMessage:NSLocalizedString(@"Reload transactions data failed , Please retry again.", nil) confirmStr:NSLocalizedString(@"Retry", nil) confirm:^{
                DialogProgress *next = [[DialogProgress alloc] initWithMessage:NSLocalizedString(@"reload_tx_please_wait", nil)];
                [next showInWindow:self.controller.view.window completion:^{
                    [self syncWallet:next restartPeers:retry];
                }];
            }];
            dialogAlert.touchOutSideToDismiss = false;
            if (!top.isBeingDismissed) {
                [dialogAlert showInWindow:window];
                return;
            }
            // A retry attached to the outgoing PIN screen would keep the restart block out of reach.
            [top.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIWindow *current = self.controller.viewIfLoaded.window;
                    UIViewController *host = current.topViewController;
                    if (host && !host.isBeingDismissed) [dialogAlert showInWindow:current];
                });
            }];
        }];
#pragma clang diagnostic pop
    }           addressTxLoading:^(NSString *string) {
        [dialogProgrees setMessage:[NSString stringWithFormat:NSLocalizedString(@"tip_sync_address_tx", nil), string]];
    }];
}

+ (Setting *)getReloadTxsSetting {

    if (!reloadTxsSetting) {
        reloadTxsSetting = [[ReloadTxSetting alloc] initWithName:NSLocalizedString(@"Reload Transactions data", nil) icon:nil];

        [reloadTxsSetting setSelectBlock:^(UIViewController *controller) {
            if ([[BTAddressManager instance] noAddress]) {
                [self showMessageWithController:controller msg:@"no_private_key"];
                return;
            }
            if (reloadTime > 0 && reloadTime + 60 * 60 > (double) [[NSDate new] timeIntervalSince1970]) {
                [self showMessageWithController:controller msg:@"You can only reload transactions data in a hour.."];
            } else {
                if (![NetworkUtil isEnableWIFI] && ![NetworkUtil isEnable3G]) {
                    [self showMessageWithController:controller msg:@"tip_network_error"];
                    return;
                }
                if (![BlockUtil instance].syncSpvFinish || [TransactionsUtil getIsReloading]) {
                    [self showMessageWithController:controller msg:@"no_sync_complete"];
                    return;
                }
                DialogAlert *dialogAlert = [[DialogAlert alloc] initWithMessage:NSLocalizedString(@"Reload Transactions data?\nNeed long time.\nConsume network data.\nRecommand trying only with wrong data.", nil) confirm:^{
                    __weak ReloadTxSetting *_sslf = (ReloadTxSetting *) reloadTxsSetting;
                    _sslf.controller = controller;
                    if ([BTPasswordSeed getPasswordSeed]) {
                        [_sslf showDialogPassword];
                    } else {
                        [_sslf doAction];
                    }
                }                                                        cancel:^{
                    
                }];
                dialogAlert.touchOutSideToDismiss = false;
                [dialogAlert showInWindow:controller.view.window];
            }
        }];
    }
    return reloadTxsSetting;
}

+ (void)showMessageWithController:(UIViewController *)controller msg:(NSString *)msg {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    if ([controller respondsToSelector:@selector(showMsg:)]) {
        [controller performSelector:@selector(showMsg:) withObject:NSLocalizedString(msg, nil)];
    }
#pragma clang diagnostic pop
}

@end

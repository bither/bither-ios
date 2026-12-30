//
//  SendUtil.m
//  bither-ios
//
//  Created by 韩珍 on 2020/1/14.
//  Copyright © 2020 Bither. All rights reserved.
//

#import "SendUtil.h"
#import "NetworkUtil.h"
#import "BlockUtil.h"
#import "PeerUtil.h"
#import "BTAddress.h"
#import "BTPeerManager.h"
#import "BitherSetting.h"
#import "DialogAlert.h"

@implementation SendUtil

+ (BOOL)canSendFromAddress:(BTAddress *)address blockedMessage:(StringBlock)showMessage {
    BOOL isNoNetwork = ![NetworkUtil isEnableWIFI] && ![NetworkUtil isEnable3G];
    if (isNoNetwork) {
        showMessage(NSLocalizedString(@"tip_network_error", nil));
        return NO;
    }
    BTPeerManager *manager = [BTPeerManager instance];
    NSNumber *remaining = [BlockUtil instance].syncSpvFinish ? manager.blocksRemainingForSend : nil;
    if (!remaining) {
        if (manager.connected) {
            showMessage(NSLocalizedString(@"no_sync_complete", nil));
        } else {
            showMessage(manager.running ? NSLocalizedString(@"tip_no_peers_connected_scan", nil)
                                        : NSLocalizedString(@"tip_no_peers_connected", nil));
        }
        // PeerUtil needs a non-nil completion to share startup and resume after a checkpoint.
        [[PeerUtil instance] ensurePeerConnectionWithCompletion:^{}];
        return NO;
    }
    if (!address.isSyncComplete) {
        showMessage(NSLocalizedString(@"no_sync_complete", nil));
        return NO;
    }
    if (remaining.unsignedIntValue > 0) {
        showMessage([NSString stringWithFormat:NSLocalizedString(@"tip_sync_block_height", nil), remaining]);
        return NO;
    }
    return YES;
}

+ (void)publishTransaction:(BTTx *)transaction completion:(ErrorHandler)completion {
    // Confirmation or offline signing can outlive the original send check.
    if (![BlockUtil instance].syncSpvFinish) {
        completion([NSError errorWithDomain:CustomErrorDomain code:SPVNotReadyError
                                  userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"no_sync_complete", nil)}]);
        return;
    }
    [[BTPeerManager instance] publishTransaction:transaction completion:completion];
}

+ (void)sendWithMinerFeeMode:(MinerFeeMode)minerFeeMode minerFeeBase:(uint64_t)minerFeeBase sendBlock:(UInt64ResponseBlock)sendBlock cancelBlock:(VoidBlock)cancelBlock {
    if (minerFeeMode == DynamicFee || minerFeeBase <= 0) {
        [[BitherApi instance] queryStatsDynamicFeeBaseCallback:sendBlock andErrorCallBack:^(NSError *error) {
            DialogAlert *dialogAlert = [[DialogAlert alloc] initWithConfirmMessage:NSLocalizedString(@"dynamic_miner_fee_failure_title", nil) confirm:^{
                if (cancelBlock) {
                    cancelBlock();
                }
            }];
            dialogAlert.touchOutSideToDismiss = false;
            [dialogAlert showInWindow:[UIApplication sharedApplication].keyWindow];
        }];
    } else {
        if (sendBlock) {
            sendBlock(minerFeeBase);
        }
    }
}

@end

//
//  SendUtil.h
//  bither-ios
//
//  Created by 韩珍 on 2020/1/14.
//  Copyright © 2020 Bither. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "BitherApi.h"

NS_ASSUME_NONNULL_BEGIN

@class BTAddress;

@interface SendUtil : NSObject

// A blocked tap reports its current status once. Sending requires another tap.
+ (BOOL)canSendFromAddress:(BTAddress *)address blockedMessage:(StringBlock)showMessage;

+ (void)publishTransaction:(BTTx *)transaction completion:(ErrorHandler)completion;

+ (void)sendWithMinerFeeMode:(MinerFeeMode)minerFeeMode minerFeeBase:(uint64_t)minerFeeBase sendBlock:(UInt64ResponseBlock)sendBlock cancelBlock:(VoidBlock)cancelBlock;

@end

NS_ASSUME_NONNULL_END

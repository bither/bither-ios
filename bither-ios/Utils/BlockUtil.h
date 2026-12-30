//  BlockUtil.h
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

#import <Foundation/Foundation.h>
#import "BTBlock.h"
#import "NSString+Base58.h"
#import "NSData+Hash.h"

@protocol DowloadSpvDelegate <NSObject>
@optional

- (void)success;

- (void)error;

@end


@interface BlockUtil : NSObject

@property(nonatomic, weak) id <DowloadSpvDelegate> delegate;

+ (BlockUtil *)instance;

+ (BTBlock *)formatBlcok:(NSDictionary *)dict;

+ (BTBlock *)formatBlcokChainBlock:(NSDictionary *)dict;

- (void)syncSpvBlock;
- (void)syncSpvBlockAfterPeerReset:(BOOL)reset;
- (BOOL)interruptSPVRestore;

- (BOOL)syncSpvFinish;
// Viewing an initialized wallet does not imply that peers can start.
- (BOOL)canOpenHotWallet;
- (BOOL)checkpointSourcesUnavailable;
// Display only. Keep the warning across retries until the checkpoint is verified.
@property(nonatomic, readonly) BOOL shouldShowSPVWarning;


@end

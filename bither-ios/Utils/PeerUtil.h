//
//  PeerUtil.h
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
#import "BitherSetting.h"
#import "Reachability.h"

@interface PeerUtil : NSObject
@property(atomic, readonly) BOOL explicitlyStopped;
+ (PeerUtil *)instance;

- (void)startPeer;
// Repeated send taps share startup and only the latest banner is needed.
- (void)ensurePeerConnectionWithCompletion:(VoidBlock)completion;
- (void)spvInitializationFinished:(BOOL)success;
- (void)waitForSPVRestoreNetwork;
- (void)networkChanged:(NetworkStatus)status;
- (void)clearPeerAndRestart;

- (void)stopPeer;
// Keep the returned restart block through retries. A concurrent reload gets nil.
- (VoidBlock)stopPeerForTransactionReload;
// A delayed HD result may resume only this attempt, without blocking ordinary starts.
- (BOOL (^)(void))lateRestartForTransactionReload;
- (void)stopPeerAfterBackgroundFetch;
- (void)resumeAfterBackgroundFetch;


@end

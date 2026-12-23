//  BitherApi.m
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

#import "BitherApi.h"
#import "MarketUtil.h"
#import "GroupFileUtil.h"
#import "AFNetworking.h"
#import "AdUtil.h"
#import "SplitCoinUtil.h"
#import "BitherEngine.h"
#import "BTSettings.h"

static BitherApi *piApi;
#define kImgEn @"img_en"
#define kImgZhCN @"img_zh_CN"
#define kImgZhTW @"img_zh_TW"

@interface BitherApi ()
@property (nonatomic, assign) int isLoadImageNum;
@end

@implementation BitherApi

+ (BitherApi *)instance {
    @synchronized (self) {
        
        if (piApi == nil) {
            piApi = [[self alloc] init];
        }
    }
    return piApi;
}

// These public endpoints need no wallet cookies. A nil result lets BlockUtil try the next source.
- (void)getSPVJSON:(NSString *)url completion:(void (^)(id json))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:kMKNetworkKitRequestTimeOutInSeconds];
    request.HTTPShouldHandleCookies = NO;
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id json = nil;
        if (!error && data.length && [response isKindOfClass:NSHTTPURLResponse.class] &&
            [(NSHTTPURLResponse *)response statusCode] == 200 && [response.URL.scheme isEqual:@"https"]) {
            // mempool.space returns the tip height as a plain decimal number.
            json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(json); });
    }] resume];
}

- (void)getSpvBlockFromSource:(SPVBlockSource)source height:(uint32_t)height completion:(DictResponseBlock)callback {
    [self getSpvBlockFromSource:source height:height shouldContinue:nil completion:callback];
}

- (void)getSpvBlockFromSource:(SPVBlockSource)source height:(uint32_t)height
               shouldContinue:(BOOL (^)(void))shouldContinue completion:(DictResponseBlock)callback {
    if ([BTSettings instance].getAppMode == COLD) {
        callback(nil);
        return;
    }
    if (source == SPVBlockSourceBither) {
        [self getSPVJSON:@"https://bc1.bithernet.com/" BITHER_GET_ONE_SPVBLOCK_API completion:^(id json) {
            callback([json isKindOfClass:NSDictionary.class] ? json : nil);
        }];
        return;
    }

    NSString *tipURL, *blockURL;
    if (source == SPVBlockSourceMempool) {
        tipURL = @"https://mempool.space/api/blocks/tip/height";
        blockURL = @"https://mempool.space/api/blocks/%d";
    } else {
        tipURL = @"https://blockchain.info/" BLOCKCHAIN_INFO_GET_LASTST_BLOCK;
        blockURL = @"https://blockchain.info/" BLOCKCHAIN_GET_ONE_SPVBLOCK_API;
    }

    if (!height) {
        [self getSPVJSON:tipURL completion:^(id json) {
            // The follow-up block request can outlive a network change or an explicit stop.
            if (shouldContinue && !shouldContinue()) return;
            id tip = source == SPVBlockSourceMempool ? json : [json isKindOfClass:NSDictionary.class] ? json[@"height"] : nil;
            const int confirmations = 6;
            if (![tip isKindOfClass:NSNumber.class] || ![tip isEqual:@([tip intValue])] ||
                [tip intValue] < BLOCK_DIFFICULTY_INTERVAL + confirmations - 1) {
                callback(nil);
                return;
            }
            // The boundary block itself counts as the first confirmation.
            int confirmedHeight = [tip intValue] - (confirmations - 1);
            int boundary = confirmedHeight - confirmedHeight % BLOCK_DIFFICULTY_INTERVAL;
            [self getSpvBlockFromSource:source height:boundary completion:callback];
        }];
        return;
    }
    [self getSPVJSON:[NSString stringWithFormat:blockURL, (int)height] completion:^(id result) {
        if (source == SPVBlockSourceBlockchain) {
            id blocks = [result isKindOfClass:NSDictionary.class] ? result[@"blocks"] : nil;
            result = nil;
            if ([blocks isKindOfClass:NSArray.class]) {
                for (id block in blocks) {
                    if ([block isKindOfClass:NSDictionary.class] && ![block[@"main_chain"] isEqual:@NO]) {
                        result = block;
                        break;
                    }
                }
            }
        } else {
            result = [result isKindOfClass:NSArray.class] ? [result firstObject] : nil;
        }
        callback([result isKindOfClass:NSDictionary.class] && [result[@"height"] isEqual:@(height)] ? result : nil);
    }];
}

- (void)getInSignaturesApi:(NSString *)address fromBlock:(int)blockNo callback:(IdResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BITHER_IN_SIGNATURES_API, address, blockNo];
    [self          get:url withParams:nil networkType:BitherBitcoin completed:^(MKNetworkOperation *completedOperation) {
        if (callback) {
            callback(completedOperation.responseString);
        }
        
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
    
}

- (void)getExchangeTrend:(MarketType)marketType callback:(ArrayResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BITHER_TREND_URL, [GroupUtil getMarketValue:marketType]];
    [self          get:url withParams:nil networkType:BitherStats completed:^(MKNetworkOperation *completedOperation) {
        if (callback) {
            callback(completedOperation.responseJSON);
        }
        
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)getExchangeDepth:(MarketType)marketType callback:(ArrayResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    //[];
}
#pragma mark - getTransactionApiFromBlockChain
- (void)getTransactionApiFromBlockChain:(NSString *)address withPage:(int)page callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback{
    NSString *singeTxUrl = [NSString stringWithFormat:BLOCK_INFO_ADDRESS_TX_URL,address,page];
    //NSLog(@"%@",singeTxUrl);
    [self getBlockChainTx:singeTxUrl withParams:nil networkType:BlockChain completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
        
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
        
    } ssl:NO];
    
}
#pragma mark - getblockHeightApiFromBlockChain
- (void)getblockHeightApiFromBlockChain:(NSString *)address  callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback{
    //NSLog(@"ever Address :%@",address);
    NSString *blockHeightUrl = @"latestblock";
    [self getBlockChainBh:blockHeightUrl withParams:@{@"address": address} networkType:BlockChain completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
        
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
        
        
    } ssl:NO];
    
}
#pragma mark - getTransactionApiFrom bither.net
- (void)getTransactionApi:(NSString *)address withPage:(int)page callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback; {
    DDLogDebug(@"get %@ tx page %d from api", address, page);
    NSString *url = [NSString stringWithFormat:BC_ADDRESS_TX_URL, address, page];
    [self          get:url withParams:nil networkType:BitherBC completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)getMyTransactionApi:(NSString *)address callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BC_ADDRESS_STAT_URL, address];
    [self          get:url withParams:nil networkType:BitherBC completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
        
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)queryAddress:(NSString *)addressesStr callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    [self queryAddress:addressesStr firstEngine:[[BitherEngine instance] getBitherAndBtcComEngine] requestCount:1 callback:callback andErrorCallBack:errorCallback];
}

- (void)queryAddress:(NSString *)addressesStr firstEngine:(MKNetworkEngine *)firstEngine requestCount:(int)requestCount callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BitherEngine.isBtcCom ? BTC_COM_ADDRESSES_URL : BC_ADDRESSES_URL, addressesStr];
    [self get:url withParams:nil networkType:BitherAndBtcCom completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
    } andErrorCallback:^(NSError *error) {
        [self handleError:error firstEngine:firstEngine requestCount:requestCount retry:^(int requestCount) {
            [self queryAddress:addressesStr firstEngine:firstEngine requestCount:requestCount callback:callback andErrorCallBack:errorCallback];
        } andErrorCallBack:^{
            if (errorCallback) {
                errorCallback(error);
            }
        }];
    }];
}

- (void)queryAddressUnspent:(NSString *)address withPage:(int)page callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    [self queryAddressUnspent:address withPage:page firstEngine:[[BitherEngine instance] getBitherAndBtcComEngine] requestCount:1 callback:callback andErrorCallBack:errorCallback];
}

- (void)queryAddressUnspent:(NSString *)address  withPage:(int)page firstEngine:(MKNetworkEngine *)firstEngine requestCount:(int)requestCount callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BitherEngine.isBtcCom ? BTC_COM_ADDRESS_UNSPENT_URL : BC_ADDRESS_UNSPENT_URL, address];
    NSMutableDictionary *dict = [NSMutableDictionary new];
    dict[@"page"] = @(page);
    [self get:url withParams:dict networkType:BitherAndBtcCom completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
    } andErrorCallback:^(NSError *error) {
        [self handleError:error firstEngine:firstEngine requestCount:requestCount retry:^(int requestCount) {
            [self queryAddressUnspent:address withPage:page firstEngine:firstEngine requestCount:requestCount callback:callback andErrorCallBack:errorCallback];
        } andErrorCallBack:^{
            if (errorCallback) {
                errorCallback(error);
            }
        }];
    }];
}

- (void)getUnspentTxs:(NSString *)txHashs callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    [self getUnspentTxs:txHashs firstEngine:[[BitherEngine instance] getBCNetworkEngine] requestCount:1 callback:callback andErrorCallBack:errorCallback];
}

- (void)getUnspentTxs:(NSString *)txHashs firstEngine:(MKNetworkEngine *)firstEngine requestCount:(int)requestCount callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:BC_ADDRESS_UNSPENT_TXS_URL, txHashs];
    NSMutableDictionary *dict = [NSMutableDictionary new];
    dict[@"verbose"] = @(3);
    [self get:url withParams:dict networkType:BitherBC completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            DDLogDebug(@"api response:%@", completedOperation.responseString);
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                NSDictionary *dict = completedOperation.responseJSON;
                if (callback) {
                    callback(dict);
                }
            }
        });
    } andErrorCallback:^(NSError *error) {
        [self handleBcError:error firstEngine:firstEngine requestCount:requestCount retry:^(int requestCount) {
            [self getUnspentTxs:txHashs firstEngine:firstEngine requestCount:requestCount callback:callback andErrorCallBack:errorCallback];
        } andErrorCallBack:^{
            if (errorCallback) {
                errorCallback(error);
            }
        }];
    }];
}

- (void)getExchangeTicker:(VoidBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    [self          get:BITHER_EXCHANGE_TICKER withParams:nil networkType:BitherStats completed:^(MKNetworkOperation *completedOperation) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            if (![StringUtil isEmpty:completedOperation.responseString]) {
                [GroupFileUtil setTicker:completedOperation.responseString];
                NSDictionary *dict = completedOperation.responseJSON;
                [MarketUtil handlerResult:dict];
                
                if (callback) {
                    callback();
                }
            }
            
        });
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
        
    }];
    
}

- (void)uploadCrash:(NSString *)data callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSMutableDictionary *dict = [NSMutableDictionary new];
    dict[@"error_msg"] = data;
    [self         post:BITHER_ERROR_API withParams:dict networkType:BitherUser completed:^(MKNetworkOperation *completedOperation) {
        if (callback) {
            callback(nil);
        }
    } andErrorCallBack:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)handleBcError:(NSError *)error firstEngine:(MKNetworkEngine *)firstEngine requestCount:(int)requestCount retry:(RetryBlock)retry andErrorCallBack:(VoidBlock)errorCallback {
    if (requestCount > kTIMEOUT_REREQUEST_CNT) {
        if ([BitherEngine getNextBitherEngineWithFirstBitherEngine:firstEngine]) {
            if (retry) {
                retry(requestCount);
            }
        } else{
            if (errorCallback) {
                errorCallback();
            }
        }
    } else {
        [NSThread sleepForTimeInterval:kTIMEOUT_REREQUEST_DELAY * requestCount];
        if (retry) {
            retry(requestCount + 1);
        }
    }
}

- (void)handleError:(NSError *)error firstEngine:(MKNetworkEngine *)firstEngine requestCount:(int)requestCount retry:(RetryBlock)retry andErrorCallBack:(VoidBlock)errorCallback {
    if (requestCount > kTIMEOUT_REREQUEST_CNT) {
        if ([BitherEngine getNextBitherAndBtcComEngineWithFirstBitherAndBtcComEngine:firstEngine]) {
            if (retry) {
                retry(requestCount);
            }
        } else{
            if (errorCallback) {
                errorCallback();
            }
        }
    } else {
        [NSThread sleepForTimeInterval:kTIMEOUT_REREQUEST_DELAY * requestCount];
        if (retry) {
            retry(requestCount + 1);
        }
    }
}

- (void)queryStatsDynamicFeeBaseCallback:(UInt64ResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = BC_Q_STATS_DYNAMIC_FEE;
    [self get:url withParams:nil networkType:BitherBC completed:^(MKNetworkOperation *completedOperation) {
        if (![StringUtil isEmpty:completedOperation.responseString]) {
            NSDictionary *dict = completedOperation.responseJSON;
            if (dict && dict[@"fee_base"]) {
                uint64_t feeBase = [[dict objectForKey:@"fee_base"] unsignedLongValue];
                if (feeBase > 0 && callback) {
                    callback(feeBase);
                    return;
                }
            }
        }
        if (errorCallback) {
            errorCallback([[NSError alloc] initWithDomain:@"data error" code:400 userInfo:NULL]);
        }
    } andErrorCallback:^(NSError *error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

#pragma mark - Ad api

- (void)getAdApi {
    NSString *url = @"https://bitpie.com/bither/bither_ad.json";
    AFHTTPSessionManager *manager = [AFHTTPSessionManager manager];
    manager.responseSerializer = [AFHTTPResponseSerializer serializer];
    [manager.requestSerializer setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    self.isLoadImageNum = 0;
    
    [manager GET:url parameters:nil headers:nil progress:nil success:^(NSURLSessionDataTask * _Nonnull task, id  _Nullable responseObject) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSDictionary *responseDic = [NSJSONSerialization JSONObjectWithData:responseObject options:NSJSONReadingAllowFragments error:nil];
            if ([AdUtil isDownloadImageForNewAdDic:responseDic]) {
                [[BitherApi instance] getAdImageWithResponseDic:responseDic imageKey:kImgEn];
                [[BitherApi instance] getAdImageWithResponseDic:responseDic imageKey:kImgZhCN];
                [[BitherApi instance] getAdImageWithResponseDic:responseDic imageKey:kImgZhTW];
            }
        });
    } failure:nil];
}

- (void)getHasSplitCoinAddress:(NSString *)address splitCoin:(SplitCoin)splitCoin callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *url = [NSString stringWithFormat:SPLIT_HAS_ADDRESS,[SplitCoinUtil getPathCoinCodee:splitCoin],address];
    AFHTTPSessionManager *manager = [AFHTTPSessionManager manager];
    manager.responseSerializer = [AFHTTPResponseSerializer serializer];
    [manager GET:url parameters:nil headers:nil progress:nil success:^(NSURLSessionDataTask * _Nonnull task, id  _Nullable responseObject) {
        NSDictionary *responseDic = [NSJSONSerialization JSONObjectWithData:responseObject options:NSJSONReadingAllowFragments error:nil];
        if (callback) {
            callback(responseDic);
        }
    } failure:^(NSURLSessionDataTask * _Nullable task, NSError * _Nonnull error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)getBcdPreBlockHashCallback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSString *urlStr = BCD_PREBLOCKHASH;
    AFHTTPSessionManager *manager = [AFHTTPSessionManager manager];
    manager.responseSerializer = [AFHTTPResponseSerializer serializer];
    [manager GET:urlStr parameters:nil headers:nil progress:nil success:^(NSURLSessionDataTask * _Nonnull task, id  _Nullable responseObject) {
        NSDictionary *responseDic = [NSJSONSerialization JSONObjectWithData:responseObject options:NSJSONReadingAllowFragments error:nil];
        if (callback) {
            callback(responseDic);
        }
    } failure:^(NSURLSessionDataTask * _Nullable task, NSError * _Nonnull error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)postSplitCoinBroadcast:(BTTx *)tx splitCoin:(SplitCoin)splitCoin callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback {
    NSDictionary *dict;
    if(splitCoin == SplitBCD) {
        dict = @{@"raw_tx": [NSString hexWithData:tx.bcdToData]};
    }else{
        dict = @{@"raw_tx": [NSString hexWithData:tx.toData]};
    }

    AFHTTPSessionManager *manager = [AFHTTPSessionManager manager];
    manager.responseSerializer = [AFJSONResponseSerializer serializer];
    manager.requestSerializer = [AFJSONRequestSerializer serializer];
    manager.responseSerializer.acceptableContentTypes = [NSSet setWithObjects:@"application/json", @"text/json", @"text/javascript",@"text/html", @"text/plain", nil];
    [manager.requestSerializer setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [manager.requestSerializer setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    NSString *urlStr = [NSString stringWithFormat:SPLIT_BROADCAST, [SplitCoinUtil getPathCoinCodee:splitCoin]];
    [manager POST:urlStr parameters:dict headers:nil progress:nil success:^(NSURLSessionDataTask * _Nonnull task, id  _Nullable responseObject) {
        NSDictionary *responseDic = responseObject;
        if (callback) {
            callback(responseDic);
        }
    } failure:^(NSURLSessionDataTask * _Nullable task, NSError * _Nonnull error) {
        if (errorCallback) {
            errorCallback(error);
        }
    }];
}

- (void)getAdImageWithResponseDic:(NSDictionary *)responseDic imageKey:(NSString *)imageKey {
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
    AFURLSessionManager *manager = [[AFURLSessionManager alloc] initWithSessionConfiguration:configuration];
    NSURL *URL = [NSURL URLWithString:responseDic[imageKey]];
    NSURLRequest *request = [NSURLRequest requestWithURL:URL];
    NSString *imageName = [NSString stringWithFormat:@"%@%@.png", imageKey, [self getNowTime]];
    NSString *imgPath = [AdUtil createCacheImgPathForFileName:imageKey];
    NSURLSessionDownloadTask *downloadTask = [manager downloadTaskWithRequest:request progress:nil destination:^NSURL *(NSURL *targetPath, NSURLResponse *response) {
        NSURL *documentsDirectoryURL = [NSURL URLWithString:[NSString stringWithFormat:@"file://%@", imgPath]];
        return [documentsDirectoryURL URLByAppendingPathComponent:imageName];
    } completionHandler:^(NSURLResponse *response, NSURL *filePath, NSError *error) {
        self.isLoadImageNum += 1;
        if (self.isLoadImageNum == 3) {
            NSString *adPath = [AdUtil createCacheAdDicPath];
            [responseDic writeToFile:adPath atomically:YES];
        }
    }];
    [downloadTask resume];
}

- (NSString *)getNowTime {
    NSDate *nowDate = [NSDate date];
    NSString *timeSp = [NSString stringWithFormat:@"%d",(int)[nowDate timeIntervalSince1970]];
    return timeSp;
}


//#pragma mark - hdm api
//- (void)getHDMPasswordRandomWithHDMBid:(NSString *) hdmBid callback:(IdResponseBlock) callback andErrorCallBack:(ErrorHandler)errorCallback;{
//    [self get:[NSString stringWithFormat:@"api/v1/%@/hdm/password", hdmBid] withParams:nil networkType:BitherHDM completed:^(MKNetworkOperation *completedOperation) {
//        NSNumber *random = @([completedOperation.responseString longLongValue]);
//        NSLog(@"hdm password random:%@", random);
//        if (callback != nil) {
//            callback(random);
//        }
//    } andErrorCallback:^(NSOperation *errorOp, NSError *error) {
//        if (errorCallback) {
//            errorCallback(errorOp, error);
//        }
//    } ssl:YES];
//}
//
////- (void)changeHDMPasswordWithHDMBid:(NSString *)hdmBid andPassword:(NSString *)password
////                       andSignature:(NSString *)signature andHotAddress:(NSString *)hotAddress
////                           callback:(VoidResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback; {
////    NSDictionary *params = @{@"password" : [[password hexToData] base64EncodedString], @"signature" : signature,
////            @"hot_address" : hotAddress};
////    [self post:[NSString stringWithFormat:@"api/v1/%@/hdm/password",hdmBid] withParams:params networkType:BitherHDM completed:^(MKNetworkOperation *completedOperation) {
////        NSDictionary *dict = completedOperation.responseJSON;
////        if ([dict[@"result"] isEqualToString:@"ok"] && callback != nil) {
////            callback();
////        }
////    } andErrorCallBack:^(NSOperation *errorOp, NSError *error) {
////        if (errorCallback) {
////            errorCallback(errorOp, error);
////        }
////    } ssl:YES];
////};
////
////- (void)createHDMAddressWithHDMBid:(NSString *)hdmBid andPassword:(NSString *)password start:(int)start end:(int)end
////                           pubHots:(NSArray *) pubHots pubColds:(NSArray *)pubColds
////                          callback:(ArrayResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback; {
////    NSDictionary *params = @{@"password" : [[password hexToData] base64EncodedString], @"start" : @(start), @"end": @(end),
////            @"pub_hot": [self connect:pubHots], @"pub_cold": [self connect:pubColds]};
////    [self post:[NSString stringWithFormat:@"api/v1/%@/hdm/address/create", hdmBid] withParams:params networkType:BitherHDM completed:^(MKNetworkOperation *completedOperation) {
////        NSArray *pubRemotes = [self split:completedOperation.responseString];
////        if (callback != nil) {
////            callback(pubRemotes);
////        }
////    } andErrorCallBack:^(NSOperation *errorOp, NSError *error) {
////        if (errorCallback) {
////            errorCallback(errorOp, error);
////        }
////    } ssl:YES];
////}
////
////- (void)signatureByRemoteWithHDMBid:(NSString *)hdmBid andPassword:(NSString *)password andUnsignHash:(NSData *)unsignHash
////                           callback:(IdResponseBlock) callback andErrorCallBack:(ErrorHandler)errorCallback;{
////    NSDictionary *params = @{@"password" : [[password hexToData] base64EncodedString], @"unsign": [unsignHash base64EncodedString]};
////    [self post:[NSString stringWithFormat:@""] withParams:params networkType:BitherHDM completed:^(MKNetworkOperation *completedOperation) {
////        if (callback != nil) {
////            callback(completedOperation.responseString);
////        }
////    } andErrorCallBack:^(NSOperation *errorOp, NSError *error) {
////        if (errorCallback) {
////            errorCallback(errorOp, error);
////        }
////    } ssl:YES];
////}
////
////- (void)recoverHDMAddressWithHDMBid:(NSString *)hdmBid andPassword:(NSString *)password andSignature:(NSString *)signature
////                           callback:(DictResponseBlock)callback andErrorCallBack:(ErrorHandler)errorCallback; {
////    NSDictionary *params = @{@"password" : [[password hexToData] base64EncodedString], @"signature" : signature};
////    [self post:[NSString stringWithFormat:@""] withParams:params networkType:BitherHDM completed:^(MKNetworkOperation *completedOperation) {
////        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithDictionary:completedOperation.responseJSON];
////        dict[@"pub_hot"] = [self split:dict[@"pub_hot"]];
////        dict[@"pub_cold"] = [self split:dict[@"pub_cold"]];
////        dict[@"pub_server"] = [self split:dict[@"pub_server"]];
////        if (callback != nil) {
////            callback(dict);
////        }
////    } andErrorCallBack:^(NSOperation *errorOp, NSError *error) {
////        if (errorCallback) {
////            errorCallback(errorOp, error);
////        }
////    } ssl:YES];
////}

//- (NSString *)connect:(NSArray *)dataList;{
//    NSMutableData *result = [NSMutableData secureData];
//    for (NSData *each in dataList) {
//        [result appendUInt8:(uint8_t) each.length];
//        [result appendData:each];
//    }
//    return [result base64EncodedString];
//}
//
//- (NSArray *)split:(NSString *)str; {
//    NSData *data = [NSData dataFromBase64String:str];
//    NSMutableArray *result = [NSMutableArray new];
//    NSUInteger index = 0;
//    while (str.length > index) {
//        uint8_t l = [data UInt8AtOffset:index];
//        NSData *each = [data dataAtOffset:index + 1 length:&l];
//        index += l + 1;
//        [result addObject:each];
//    }
//    return result;
//}
//
//- (NSError *)formatHDMErrorWithOP:(MKNetworkOperation *)errorOp andError:(NSError *)error;{
//    return nil;
//}
@end

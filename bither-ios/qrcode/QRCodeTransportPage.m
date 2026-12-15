//
//  QRCodeTransportPage.m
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

#import "QRCodeTransportPage.h"
#import "BTQRCodeUtil.h"
#import "StringUtil.h"

@implementation QRCodeTransportPage
+ (QRCodeTransportPage *)formatQrCodeString:(NSString *)text {
    if (text.length == 0 || ![BTQRCodeUtil verifyQrcodeTransport:text]) {
        return nil;
    }
    NSArray<NSString *> *fields = [BTQRCodeUtil splitQRCode:text];
    QRCodeTransportPage *page = [[QRCodeTransportPage alloc] init];
    page.sumPage = 1;
    page.content = text;
    if (![StringUtil isPureLongLong:fields.firstObject]) {
        return page;
    }
    // A numeric legacy public key is longer than any valid page number.
    long long lastPage = fields.firstObject.longLongValue;
    if (lastPage >= INT_MAX && [self isValidMonitorQRCode:text]) {
        return page;
    }
    if (fields.count < 2 || fields[1].length == 0) {
        return nil;
    }
    if (![StringUtil isPureLongLong:fields[1]]) {
        return page;
    }

    NSUInteger offset = fields[0].length + fields[1].length + 2;
    long long currentPage = fields[1].longLongValue;
    if (offset >= text.length || lastPage < 0 || lastPage >= INT_MAX ||
            currentPage < 0 || currentPage > lastPage) {
        return nil;
    }
    page.sumPage = (int)lastPage + 1;
    page.currentPage = (int)currentPage;
    page.content = [text substringFromIndex:offset];
    return page;
}

+ (BOOL)isValidMonitorQRCode:(NSString *)content {
    if (content.length == 0) {
        return NO;
    }
    NSPredicate *publicKey = [NSPredicate predicateWithFormat:@"SELF MATCHES %@",
                              @"\\+?(?:0[23][0-9a-fA-F]{64}|04[0-9a-fA-F]{128})"];
    for (NSString *key in [BTQRCodeUtil splitQRCode:content]) {
        if (![publicKey evaluateWithObject:key]) {
            return NO;
        }
    }
    return YES;
}

+ (NSString *)formatQRCodeTran:(NSArray *)qrCodeTransportPages {
    NSString *transportString = @"";
    for (QRCodeTransportPage *qrPage in qrCodeTransportPages) {
        if (![StringUtil isEmpty:[qrPage content]]) {
            transportString = [transportString stringByAppendingString:[qrPage content]];
        }
    }
    return [BTQRCodeUtil decodeQrCodeString:transportString];

}

+ (NSArray *)getQrCodeStringList:(NSString *)str {
    str = [BTQRCodeUtil encodeQrCodeString:str];
    NSMutableArray *array = [NSMutableArray new];
    NSInteger num = [BTQRCodeUtil getNumOfQrCodeString:str.length];
    NSInteger sumLength = str.length + num * 6;
    NSInteger pageSize = sumLength / num;
    for (NSInteger i = 0; i < num; i++) {
        NSInteger start = i * pageSize;
        NSInteger end = (i + 1) * pageSize;
        if (start > str.length - 1) {
            continue;
        }
        if (end > str.length) {
            end = str.length;
        }
        NSString *splitStr = [str substringWithRange:NSMakeRange(start, end - start)];
        NSString *pageString = @"";
        NSArray *a = [[NSArray alloc] initWithObjects:[NSString stringWithFormat:@"%ld", num - 1], [NSString stringWithFormat:@"%ld", (long)i], @"", nil];
        pageString = [BTQRCodeUtil joinedQRCode:a];
        [array addObject:[pageString stringByAppendingString:splitStr]];
    }
    return array;
}

+ (NSArray *)oldGetQrCodeStringList:(NSString *)str {
    str = [BTQRCodeUtil oldEncodeQrCodeString:str];
    NSMutableArray *array = [NSMutableArray new];
    NSInteger num = [BTQRCodeUtil getNumOfQrCodeString:str.length];
    NSInteger sumLength = str.length + num * 6;
    NSInteger pageSize = sumLength / num;
    for (NSInteger i = 0; i < num; i++) {
        NSInteger start = i * pageSize;
        NSInteger end = (i + 1) * pageSize;
        if (start > str.length - 1) {
            continue;
        }
        if (end > str.length) {
            end = str.length;
        }
        NSString *splitStr = [str substringWithRange:NSMakeRange(start, end - start)];
        NSString *pageString = @"";
        if (num > 1) {
            NSArray *array = [[NSArray alloc] initWithObjects:[NSString stringWithFormat:@"%ld", num - 1], [NSString stringWithFormat:@"%ld", (long)i], @"", nil];
            pageString = [BTQRCodeUtil oldJoinedQRCode:array];
        }
        [array addObject:[pageString stringByAppendingString:splitStr]];
    }
    return array;
}


- (BOOL)hasNextPage {
    return self.currentPage + 1 < self.sumPage;
}

@end


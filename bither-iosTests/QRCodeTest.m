//
//  QRCodeTest.m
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

#import <XCTest/XCTest.h>
#import "QRCodeTransportPage.h"
#import "QRCodeTxTransport.h"
#import "ScanQrCodeTransportViewController.h"
#import "StringUtil.h"

@interface QRCodeTest : XCTestCase <ScanQrCodeDelegate>
@property (nonatomic, copy) NSString *scanResult;

@end

@implementation QRCodeTest

- (void)testPageBoundaries {
    for (NSString *text in @[@"", @"1", @"1/0", @"1:0", @"0/0/", @"1:1:", @"-1/0/A",
                             @"1/-1/A", @"0/1/A", @"2147483647/0/A", @"1/4294967296/A"]) {
        XCTAssertNil([QRCodeTransportPage formatQrCodeString:text], @"%@", text);
    }
    XCTAssertEqualObjects([QRCodeTransportPage formatQrCodeString:@"0:0:A"].content, @"A");
    XCTAssertEqualObjects([QRCodeTransportPage formatQrCodeString:@"1/0//"].content, @"/");
}

- (void)testMonitorPublicKeys {
    NSString *key = @"0279BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798";
    NSString *numeric = @"020000000000000000000000000000000000000000000000000000000000000001";
    NSString *bad = [key stringByAppendingString:[@"G" stringByPaddingToLength:64 withString:@"0" startingAtIndex:0]];
    NSString *validList = [NSString stringWithFormat:@"+%@/%@", key, key.lowercaseString];
    NSString *invalidList = [NSString stringWithFormat:@"%@:%@", key, bad];
    XCTAssertEqualObjects([QRCodeTransportPage formatQrCodeString:numeric].content, numeric);
    XCTAssertTrue([QRCodeTransportPage isValidMonitorQRCode:validList]);
    XCTAssertFalse([QRCodeTransportPage isValidMonitorQRCode:bad]);
    XCTAssertFalse([QRCodeTransportPage isValidMonitorQRCode:invalidList]);
    XCTAssertFalse([QRCodeTransportPage isValidMonitorQRCode:[key stringByAppendingString:@"+"]]);
    XCTAssertNil([QRCodeTxTransport formatQRCodeTransport:key]);
    XCTAssertNil([QRCodeTxTransport formatQRCodeTransport:[@"+" stringByAppendingString:key]]);
}

- (void)testTruncatedSigningRequests {
    NSString *addressHex = @"00751E76E8199196D454941C45D1B3A323F1433BD6";
    NSString *change = [NSString stringWithFormat:@"V1/%@/%@/1/1/%@", addressHex, addressHex, addressHex];
    NSString *hdPrefix = [NSString stringWithFormat:@"V5/%@/1/%@/1/", addressHex, addressHex];
    XCTAssertNil([QRCodeTxTransport formatQRCodeTransport:change]);
    XCTAssertNil([QRCodeTxTransport formatQRCodeTransport:[hdPrefix stringByAppendingString:@"0"]]);
    XCTAssertNil([QRCodeTxTransport formatQRCodeTransport:[hdPrefix stringByAppendingString:@"0$7"]]);
}

- (void)handleResult:(NSString *)result byReader:(ScanQrCodeViewController *)reader {
    self.scanResult = result;
}

- (void)testWrongPageAndChangedTotalPreserveProgress {
    ScanQrCodeTransportViewController *scan = [[ScanQrCodeTransportViewController alloc]
            initWithDelegate:self title:nil pageName:@"QR"];
    [scan.scanDelegate handleResult:@"2/1/b" byReader:nil];
    XCTAssertTrue([scan.scanMessage containsString:@"1"]);
    [scan.scanDelegate handleResult:@"2/0/a" byReader:nil];
    [scan.scanDelegate handleResult:@"1/1/x" byReader:nil];
    XCTAssertNil(self.scanResult);
    [scan.scanDelegate handleResult:@"2/1/b" byReader:nil];
    [scan.scanDelegate handleResult:@"2/2/c" byReader:nil];
    XCTAssertEqualObjects(self.scanResult, @"abc");
}

- (void)setUp
{
    [super setUp];
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown
{
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [super tearDown];
}

- (void)testExample
{
    NSString * QRCodeStr=@"19jnfQFH8oJ2zejk2Chnqr39Jn2gkbeccs:b9879dc940f1b4ff0565b1a27a87c6e2091b2727b6ee03f80462dfa8c824900eef96a0728d54a486cd31e906973a8c9f:a332cf42d67705a6cfdec0c903cef606:6f73ea0a359d02b1";

    NSArray * qrCodeArray=[QRCodeTransportPage getQrCodeStringList:QRCodeStr];
    NSMutableArray *qrCodeTranList=[NSMutableArray new];
    for (NSString * str in qrCodeArray) {
        [qrCodeTranList addObject:[QRCodeTransportPage formatQrCodeString:str]];
    }
    NSString * result=[QRCodeTransportPage formatQRCodeTran:qrCodeTranList];
    //NSString * decodeStr=[StringUtil decodeQrCodeString:result];
   // XCTAssertTrue([QRCodeStr isEqualToString:decodeStr], @"qrcode");
   
}

@end

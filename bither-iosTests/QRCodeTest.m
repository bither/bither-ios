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
#import "TransactionsUtil.h"
#import "HDAccountMonitoredSendViewController.h"
#import <Bitheri/BTHDAccount.h>
#import <Bitheri/BTIn.h>

@interface HDAccountMonitoredSendViewController (SigningTests)
- (NSString *)signingAddressForTransaction:(BTTx *)tx addresses:(NSArray<BTHDAccountAddress *> *)addresses;
- (BTBIP32Key *)segwitSigningKeyForAddress:(BTHDAccountAddress *)address;
- (BOOL)verifyColdSignature:(NSData *)reply forInput:(BTIn *)input segwitKey:(BTBIP32Key *)segwitKey;
@end

@interface QRSigningAccount : BTHDAccount
@property(nonatomic, strong) BTBIP32Key *root;
@property(nonatomic, copy) NSString *internalAddress;
@end

@implementation QRSigningAccount
- (NSString *)addressForPath:(PathType)path { return self.internalAddress; }
- (NSData *)getExternalPub:(PathType)path { return [self.root deriveSoftened:0].getPubKeyExtended; }
- (NSData *)getInternalPub:(PathType)path { return [self.root deriveSoftened:1].getPubKeyExtended; }
@end

@interface QRSigningTx : BTTx
@property(nonatomic, copy) NSData *signingHash;
@end

@implementation QRSigningTx
- (NSData *)getSegwitUnsignedInHashesForRedeemScript:(NSData *)script btIn:(BTIn *)input {
    return self.signingHash;
}
@end

@interface QRCodeTest : XCTestCase <ScanQrCodeDelegate>
@property (nonatomic, copy) NSString *scanResult;

@end

@implementation QRCodeTest

- (void)testMonitoredSegwitSignaturesMatchBranchAndTransaction {
    QRSigningAccount *account = [QRSigningAccount new];
    account.root = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
    HDAccountMonitoredSendViewController *screen = [HDAccountMonitoredSendViewController new];
    screen.address = account;
    QRSigningTx *tx = [QRSigningTx new];
    [screen setValue:tx forKey:@"tx"];
    for (int branch = 0; branch <= 1; branch++) {
        BTBIP32Key *child = [[account.root deriveSoftened:branch] deriveSoftened:3];
        PathType path = branch ? INTERNAL_BIP49_PATH : EXTERNAL_BIP49_PATH;
        BTHDAccountAddress *address = [[BTHDAccountAddress alloc] initWithPub:child.pubKey
                path:path index:3 andSyncedComplete:YES];
        BTBIP32Key *key = [screen segwitSigningKeyForAddress:address];
        XCTAssertEqualObjects(key.pubKey, child.pubKey);
        NSMutableData *script = [NSMutableData data];
        [script appendScriptPubKeyForAddress:child.toSegwitAddress];
        [tx addInputHash:child.pubKey.SHA256_2 index:0 script:script];
        BTIn *input = tx.ins.lastObject;
        tx.signingHash = child.pubKey.SHA256_2;
        NSData *signature = [BTHDAccountUtil getSign:child.key unsignedHash:tx.signingHash];
        NSData *witness = [BTHDAccountUtil getWitness:child.pubKey sign:signature];
        XCTAssertTrue([screen verifyColdSignature:witness forInput:input segwitKey:key]);
        input.inScript = child.getRedeemScript;
        XCTAssertFalse([screen verifyColdSignature:witness forInput:input segwitKey:key]);
        input.inScript = script;
        NSMutableData *padded = witness.mutableCopy;
        uint8_t extra = 0;
        [padded replaceBytesInRange:NSMakeRange(1 + signature.length, 0) withBytes:&extra length:1];
        ((uint8_t *)padded.mutableBytes)[1]++;
        XCTAssertFalse([screen verifyColdSignature:padded forInput:input segwitKey:key]);
        NSMutableData *modified = witness.mutableCopy;
        uint8_t *bytes = modified.mutableBytes;
        bytes[1 + bytes[1]] = SIG_HASH_NONE;
        XCTAssertFalse([screen verifyColdSignature:modified forInput:input segwitKey:key]);
        XCTAssertFalse([screen verifyColdSignature:[witness subdataWithRange:NSMakeRange(0, 2)] forInput:input segwitKey:key]);
        tx.signingHash = signature.SHA256_2;
        XCTAssertFalse([screen verifyColdSignature:witness forInput:input segwitKey:key]);
        address.index++;
        XCTAssertNil([screen segwitSigningKeyForAddress:address]);
    }
}

// Fixed replies from bitherj, so signing and verification cannot share a digest bug.
- (void)testMixedColdRepliesFromAndroid {
    QRSigningTx *tx = [QRSigningTx new];
    tx.txVer = 1;
    tx.txLockTime = 0;
    tx.isSegwitAddress = YES;
    NSMutableData *hash = [NSMutableData dataWithLength:32];
    [tx addInputHash:hash.copy index:0 script:[@"76A914154A3920D2BC1202DA57C6D92ED7F1A82F159C3988AC" hexToData]];
    ((uint8_t *)hash.mutableBytes)[0] = 1;
    [tx addInputHash:hash index:0 script:[@"A914A515B9DB408215C309526675E4A54A1D8377770787" hexToData]];
    [tx addOutputAddress:@"1B7DriPD5DAWhZeZ3owd3HjkTbGUDtrHje" amount:75000];
    [tx addOutputAddress:@"1CizyKKSiUqA9V11TrVnnWCTybGqHjwdwB" amount:23405];

    BTBIP32Key *key = [BTBIP32Key new];
    key.pubKey = [@"02160F35477B02CF2EE26D765F0B412B534D956ED80B91080F502F737C0DE8A20C" hexToData];
    tx.signingHash = [tx hashForSignatureWitness:1 connectedScript:key.getRedeemScript
            type:SIG_HASH_ALL prevValue:50000 anyoneCanPay:NO coin:BTC];
    XCTAssertEqualObjects(tx.signingHash, [@"0066B4B6BD563D7FE69857EF3C280AAA4D1190AE476CFA58A82CE20582FF9B2B" hexToData]);
    NSData *legacy = [@"47304402204FFA3056A0C5CB03E5AFF08377C3E1A5FB60E926433AE291D28C8263B09975"
            @"6802203E36BDDE285B1B1C59C2343CF7A9CD37850E1798D92C025831B7BC1ED21DA9AD01"
            @"21023C8DFB2A8626366A6AA4D69D944201023FA8CD471EDA6944C9638CC8F5903BBE" hexToData];
    NSData *witness = [@"02483045022100BC9942352AB6A3590A3DB8B31057F08FBBA075AC2BCB6F75EC4CDBE38F"
            @"D3E59C02206E8C794AAC6E0EACF7149D1E1C12D180F400AFD3BB0AE872A4D1C5F48230B2"
            @"0D012102160F35477B02CF2EE26D765F0B412B534D956ED80B91080F502F737C0DE8A20C" hexToData];
    HDAccountMonitoredSendViewController *screen = [HDAccountMonitoredSendViewController new];
    [screen setValue:tx forKey:@"tx"];
    XCTAssertTrue([screen verifyColdSignature:legacy forInput:tx.ins[0] segwitKey:nil]);
    XCTAssertTrue([screen verifyColdSignature:witness forInput:tx.ins[1] segwitKey:key]);
    XCTAssertFalse([screen verifyColdSignature:witness forInput:tx.ins[0] segwitKey:nil]);
    XCTAssertFalse([screen verifyColdSignature:legacy forInput:tx.ins[1] segwitKey:key]);
    // Unsupported formats must be rejected even with the original signed digest.
    tx.txVer = 2;
    XCTAssertFalse([screen verifyColdSignature:witness forInput:tx.ins[1] segwitKey:key]);
    tx.txVer = 1;
    tx.txLockTime = 1;
    XCTAssertFalse([screen verifyColdSignature:legacy forInput:tx.ins[0] segwitKey:nil]);
    XCTAssertFalse([screen verifyColdSignature:witness forInput:tx.ins[1] segwitKey:key]);
}

- (void)testLegacyColdSignaturesMustMatchEveryPreviousOutput {
    BTKey *first = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]].key;
    BTKey *second = [BTKey keyWithSecret:first.publicKey.SHA256_2 compressed:NO];
    XCTAssertEqual(first.publicKey.length, 33u);
    XCTAssertEqual(second.publicKey.length, 65u);
    BTTx *tx = [BTTx new];
    [tx addInputHash:first.publicKey.SHA256_2 index:0 script:first.getRedeemScript];
    [tx addInputHash:second.publicKey.SHA256_2 index:1 script:second.getRedeemScript];
    [tx addOutputAddress:first.address amount:10000];

    // Each reply is valid for the signer's own script, even if it belongs to the wrong input.
    NSData *(^reply)(NSUInteger, BTKey *) = ^NSData *(NSUInteger index, BTKey *key) {
        NSData *hash = [tx hashForSignature:index connectedScript:key.getRedeemScript sigHashType:SIG_HASH_ALL];
        NSMutableData *data = [NSMutableData data];
        [data appendScriptPushData:[BTHDAccountUtil getSign:key unsignedHash:hash]];
        [data appendScriptPushData:key.publicKey];
        return data;
    };
    NSData *signature = reply(0, first);
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:@[signature]]);
    NSArray *wrong = @[signature, reply(1, first)];
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:wrong]);
    BTIn *input = tx.ins[1];
    XCTAssertEqualObjects(input.inScript, second.getRedeemScript);
    XCTAssertNil([tx.ins[0] inSignature]);
    XCTAssertNil(input.inSignature);

    NSArray *valid = @[signature, reply(1, second)];
    XCTAssertTrue([TransactionsUtil signLegacyTransaction:tx withColdSignatures:valid]);
    XCTAssertTrue(tx.isSigned);
}

- (void)testLegacyColdSignatureRequiresOriginalScriptAndValidSignature {
    BTKey *key = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]].key;
    BTTx *tx = [BTTx new];
    [tx addInputHash:key.publicKey.SHA256_2 index:0 script:key.getRedeemScript];
    [tx addOutputAddress:key.address amount:10000];
    BTIn *input = tx.ins.firstObject;
    NSMutableData *reply = [NSMutableData data];
    [reply appendScriptPushData:[BTHDAccountUtil getSign:key unsignedHash:[tx getUnsignedInHashesForIn:input]]];
    [reply appendScriptPushData:key.publicKey];

    input.inScript = nil;
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:@[reply]]);
    XCTAssertNil(input.inScript);
    input.inScript = key.getRedeemScript;
    NSData *truncated = [reply subdataWithRange:NSMakeRange(0, reply.length - 1)];
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:@[truncated]]);
    NSMutableData *extra = reply.mutableCopy;
    [extra appendUInt8:0];
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:@[extra]]);
    XCTAssertNil(input.inSignature);
    [tx addOutputAddress:key.address amount:546];
    XCTAssertFalse([TransactionsUtil signLegacyTransaction:tx withColdSignatures:@[reply]]);
}

- (void)testMixedTransactionChecksLegacySignatureAndPreviousOutput {
    BTBIP32Key *root = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
    BTBIP32Key *key = [root deriveSoftened:1];
    BTTx *tx = [BTTx new];
    tx.isSegwitAddress = YES;
    NSMutableData *segwitScript = [NSMutableData data];
    [segwitScript appendScriptPubKeyForAddress:root.toSegwitAddress];
    [tx addInputHash:root.pubKey.SHA256_2 index:0 script:segwitScript];
    [tx addInputHash:key.pubKey.SHA256_2 index:1 script:key.getRedeemScript];
    [tx addOutputAddress:root.address amount:10000];
    HDAccountMonitoredSendViewController *screen = [HDAccountMonitoredSendViewController new];
    [screen setValue:tx forKey:@"tx"];
    BTIn *input = tx.ins[1];
    NSData *hash = [tx getUnsignedInHashesForIn:input];
    NSData *(^reply)(BTBIP32Key *) = ^NSData *(BTBIP32Key *signer) {
        NSMutableData *data = [NSMutableData data];
        [data appendScriptPushData:[BTHDAccountUtil getSign:signer.key unsignedHash:hash]];
        [data appendScriptPushData:signer.pubKey];
        return data;
    };
    NSData *signature = reply(key);
    XCTAssertTrue([screen verifyColdSignature:signature forInput:input segwitKey:nil]);
    XCTAssertFalse([screen verifyColdSignature:reply(root) forInput:input segwitKey:nil]);
    XCTAssertFalse([screen verifyColdSignature:[signature subdataWithRange:NSMakeRange(0, 1)] forInput:input segwitKey:nil]);
    [tx addOutputAddress:key.address amount:546];
    XCTAssertFalse([screen verifyColdSignature:signature forInput:input segwitKey:nil]);

    for (NSNumber *type in @[@(SIG_HASH_NONE), @(SIG_HASH_SINGLE)]) {
        uint8_t flag = type.unsignedCharValue;
        NSData *digest = [tx hashForSignature:input.inSn connectedScript:input.inScript sigHashType:flag];
        NSMutableData *sig = [[key.key sign:digest] mutableCopy];
        [sig appendUInt8:flag];
        NSMutableData *legacy = [NSMutableData data];
        [legacy appendScriptPushData:sig];
        [legacy appendScriptPushData:key.pubKey];
        XCTAssertTrue([screen verifyColdSignature:legacy forInput:input segwitKey:nil]);
        ((uint8_t *)legacy.mutableBytes)[sig.length] = SIG_HASH_ALL;
        XCTAssertFalse([screen verifyColdSignature:legacy forInput:input segwitKey:nil]);
    }
}

- (void)testSweepWithoutInternalAddressesUsesOnlyAMatchingFirstInput {
    QRSigningAccount *account = [QRSigningAccount new];
    account.root = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
    HDAccountMonitoredSendViewController *screen = [HDAccountMonitoredSendViewController new];
    screen.address = account;
    for (NSNumber *branch in @[@(EXTERNAL_ROOT_PATH), @(EXTERNAL_BIP49_PATH)]) {
        BTBIP32Key *key = [[account.root deriveSoftened:0] deriveSoftened:3];
        BTHDAccountAddress *sender = [[BTHDAccountAddress alloc] initWithPub:key.pubKey
                path:branch.intValue index:3 andSyncedComplete:YES];
        BTTx *tx = [BTTx new];
        NSMutableData *script = [NSMutableData data];
        [script appendScriptPubKeyForAddress:sender.address];
        [tx addInputHash:key.pubKey.SHA256_2 index:0 script:script];
        [tx addOutputAddress:account.root.address amount:10000];
        account.internalAddress = nil;
        XCTAssertEqualObjects([screen signingAddressForTransaction:tx addresses:@[sender]], sender.address);
        // A sweep must also ignore an unrelated internal record when one is present.
        account.internalAddress = account.root.address;
        XCTAssertEqualObjects([screen signingAddressForTransaction:tx addresses:@[sender]], sender.address);
        XCTAssertNil([screen signingAddressForTransaction:tx addresses:@[]]);
        BTHDAccountAddress *different = [[BTHDAccountAddress alloc] initWithPub:account.root.pubKey
                path:branch.intValue index:0 andSyncedComplete:YES];
        XCTAssertNil([screen signingAddressForTransaction:tx addresses:@[different]]);
        account.internalAddress = nil;
        [tx addOutputAddress:key.address amount:546];
        XCTAssertNil([screen signingAddressForTransaction:tx addresses:@[sender]]);
    }
}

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

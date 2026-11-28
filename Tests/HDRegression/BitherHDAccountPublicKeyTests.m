// Synthetic fixtures only; no wallet startup, camera, peers, or transaction publication.
#import <XCTest/XCTest.h>
#import <Bitheri/BTHDAccount.h>
#import <Bitheri/BTHDAccountAddress.h>
#import <Bitheri/BTBIP32Key.h>
#import <Bitheri/BTTx.h>
#import <Bitheri/BTIn.h>
#import <Bitheri/BTQRCodeUtil.h>
#import <Bitheri/BTHDAccountUtil.h>
#import <Bitheri/NSString+Base58.h>
#import <Bitheri/NSData+Hash.h>
#import "Controllers/Hot/HDAccountMonitoredSendViewController.h"
#import "qrcode/QrCodeViewController.h"
#import "QRCodeTxTransport.h"
#import "qrcode/ScanQrCodeTransportViewController.h"

@interface HDAccountMonitoredSendViewController (HDRegressionEntryPoints)
- (void)onSendTxConfirmed:(BTTx *)tx;
- (void)handleResult:(NSString *)result byReader:(ScanQrCodeViewController *)reader;
@end

@interface HDRegressionAccount : BTHDAccount
@property NSData *ordinaryExternal;
@property NSData *segwitExternal;
@property NSData *segwitInternal;
@property NSArray *signingAddresses;
@property NSString *fixtureAddress;
@end
@implementation HDRegressionAccount
- (NSArray *)getSigningAddressesForInputs:(NSArray *)inputs { return self.signingAddresses; }
- (NSData *)getExternalPub:(PathType)path { return path == EXTERNAL_BIP49_PATH ? self.segwitExternal : self.ordinaryExternal; }
- (NSData *)getInternalPub:(PathType)path { return path == INTERNAL_BIP49_PATH ? self.segwitInternal : self.ordinaryExternal; }
- (NSString *)addressForPath:(PathType)path { return self.fixtureAddress; }
@end

@interface HDRegressionTransaction : BTTx
@property NSArray<NSNumber *> *previousValues;
@property NSArray<NSData *> *assembledScripts;
@property NSArray<NSData *> *assembledWitnesses;
@property NSArray<NSData *> *previousOutputScripts;
@end
@implementation HDRegressionTransaction
- (uint64_t)feeForTransaction { return 1000; }
- (NSData *)getSegwitUnsignedInHashesForRedeemScript:(NSData *)script btIn:(BTIn *)input {
    return [self hashForSignatureWitness:input.inSn connectedScript:script type:[self getSigHashType]
                               prevValue:self.previousValues[input.inSn].unsignedLongLongValue
                            anyoneCanPay:NO coin:BTC];
}
- (BOOL)signWithSignatures:(NSArray *)signatures {
    self.assembledScripts = [signatures copy];
    self.assembledWitnesses = [self.witnesses copy];
    return NO; // Stop before the controller's finalSend path; deliberately no ECDSA validation.
}
@end

@interface HDRegressionStoryboard : UIStoryboard
@property QrCodeViewController *qr;
@end
@implementation HDRegressionStoryboard
- (__kindof UIViewController *)instantiateViewControllerWithIdentifier:(NSString *)identifier {
    XCTAssertEqualObjects(identifier, @"QrCode");
    self.qr = [QrCodeViewController new];
    return self.qr;
}
@end
@interface HDRegressionNavigation : UINavigationController
@property UIViewController *capturedController;
@end
@implementation HDRegressionNavigation
- (void)pushViewController:(UIViewController *)controller animated:(BOOL)animated { self.capturedController = controller; }
- (void)popViewControllerAnimated:(BOOL)animated {}
- (void)popToViewController:(UIViewController *)controller animated:(BOOL)animated {}
@end
@interface HDRegressionController : HDAccountMonitoredSendViewController
@property HDRegressionStoryboard *fixtureStoryboard;
@property HDRegressionNavigation *fixtureNavigation;
@property NSString *recipient;
@end
@implementation HDRegressionController
- (void)viewDidLoad {}
- (void)viewWillAppear:(BOOL)animated {}
- (void)viewDidAppear:(BOOL)animated {}
- (UIStoryboard *)storyboard { return self.fixtureStoryboard; }
- (UINavigationController *)navigationController { return self.fixtureNavigation; }
- (NSString *)getToAddress { return self.recipient; }
- (void)showAlertWithMessage:(NSString *)message {}
- (void)finalSend { XCTFail(@"Regression fixtures must never publish a transaction"); }
- (void)scanBitherColdToSign {}
@end
@interface HDRegressionPresenter : UIViewController
@end
@implementation HDRegressionPresenter
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion { if (completion) completion(); }
@end
@interface HDRegressionReader : ScanQrCodeTransportViewController
@property UIViewController *fixturePresenter;
@end
@implementation HDRegressionReader
- (void)viewDidLoad {}
- (void)viewWillAppear:(BOOL)animated {}
- (void)viewDidAppear:(BOOL)animated {}
- (void)viewWillDisappear:(BOOL)animated {}
- (void)viewDidDisappear:(BOOL)animated {}
- (UIViewController *)presentingViewController { return self.fixturePresenter; }
- (void)vibrate {}
- (void)playSuccessSound {}
@end

@interface BitherHDAccountPublicKeyTests : XCTestCase
@property HDRegressionController *controller;
@property HDRegressionTransaction *transaction;
@property NSArray<BTBIP32Key *> *expectedKeys;
@property NSArray<NSNumber *> *paths;
@end
@implementation BitherHDAccountPublicKeyTests
- (void)configurePaths:(NSArray<NSNumber *> *)paths {
    XCTAssertTrue(NSThread.isMainThread);
    self.paths = paths;
    BTBIP32Key *master = [[BTBIP32Key alloc] initWithSeed:[@"000102030405060708090a0b0c0d0e0f" hexToData]];
    BTBIP32Key *ordinary = [[[[master deriveHardened:44] deriveHardened:0] deriveHardened:0] deriveSoftened:0];
    BTBIP32Key *segwit = [[[master deriveHardened:49] deriveHardened:0] deriveHardened:0];
    BTBIP32Key *external = [segwit deriveSoftened:0];
    BTBIP32Key *internal = [segwit deriveSoftened:1];
    HDRegressionAccount *account = [HDRegressionAccount new];
    account.ordinaryExternal = ordinary.getPubKeyExtended;
    account.segwitExternal = external.getPubKeyExtended;
    account.segwitInternal = internal.getPubKeyExtended;
    account.fixtureAddress = [ordinary deriveSoftened:0].address;
    NSMutableArray *addresses = [NSMutableArray array], *keys = [NSMutableArray array], *values = [NSMutableArray array], *previousScripts = [NSMutableArray array];
    self.transaction = [HDRegressionTransaction new];
    self.transaction.coin = BTC;
    // Address derivation indices differ from both input positions and previous-output indices.
    NSArray<NSNumber *> *addressIndices = @[@19, @3, @41, @7, @28];
    for (NSUInteger i = 0; i < paths.count; i++) {
        PathType path = paths[i].intValue;
        BTBIP32Key *branch = path == EXTERNAL_ROOT_PATH ? ordinary : (path == INTERNAL_BIP49_PATH ? internal : external);
        BTBIP32Key *key = [branch deriveSoftened:addressIndices[i].unsignedIntValue];
        [keys addObject:key];
        BTHDAccountAddress *address = [BTHDAccountAddress new];
        address.pathType = path;
        address.index = addressIndices[i].intValue;
        [addresses addObject:address];
        NSMutableData *hash = [NSMutableData dataWithLength:32];
        ((uint8_t *)hash.mutableBytes)[0] = (uint8_t)(i + 1);
        ((uint8_t *)hash.mutableBytes)[31] = (uint8_t)(0xa0 + i);
        NSMutableData *witnessProgram = [NSMutableData dataWithBytes:(uint8_t[]){0x00, 0x14} length:2];
        [witnessProgram appendData:key.pubKey.hash160];
        NSMutableData *p2shScript = [NSMutableData dataWithBytes:(uint8_t[]){0xa9, 0x14} length:2];
        [p2shScript appendData:witnessProgram.hash160];
        [p2shScript appendBytes:(uint8_t[]){0x87} length:1];
        NSData *previousScript = path == EXTERNAL_ROOT_PATH ? key.getRedeemScript : p2shScript;
        [self.transaction addInputHash:hash index:(uint32_t)(i + 5) script:previousScript];
        [previousScripts addObject:previousScript];
        [values addObject:@(20000000 + i * 1000000)];
    }
    self.expectedKeys = keys;
    account.signingAddresses = addresses;
    self.transaction.previousValues = values;
    self.transaction.previousOutputScripts = previousScripts;
    [self.transaction addOutputAddress:account.fixtureAddress amount:10000000];
    self.controller = [HDRegressionController new];
    self.controller.fixtureStoryboard = [HDRegressionStoryboard new];
    self.controller.fixtureNavigation = [HDRegressionNavigation new];
    self.controller.recipient = account.fixtureAddress;
    self.controller.address = account;
    self.controller.view = [UIView new];
    UITextField *recipientField = [UITextField new];
    recipientField.text = self.controller.recipient;
    [self.controller.view addSubview:recipientField];
    [self.controller setValue:recipientField forKey:@"tfAddress"];
    [self.controller setValue:self.transaction forKey:@"tx"];
}
- (void)assertPreSignForPaths:(NSArray<NSNumber *> *)paths {
    [self configurePaths:paths];
    [self.controller onSendTxConfirmed:self.transaction];
    XCTAssertTrue(self.transaction.isSegwitAddress);
    XCTAssertNotNil(self.controller.fixtureNavigation.capturedController);
    QRCodeTxTransport *transport = [QRCodeTxTransport formatQRCodeTransport:self.controller.fixtureStoryboard.qr.content];
    XCTAssertNotNil(transport);
    XCTAssertEqual(self.transaction.ins.count, paths.count);
    XCTAssertEqual(transport.hashList.count, paths.count);
    XCTAssertEqual(transport.pathTypeIndexes.count, paths.count);
    if (transport.hashList.count != paths.count || transport.pathTypeIndexes.count != paths.count) return;
    XCTAssertEqual(transport.txTransportType, TxTransportTypeColdHD);
    XCTAssertEqualObjects([transport.pathTypeIndexes valueForKey:@"pathType"], paths);
    XCTAssertEqualObjects([transport.pathTypeIndexes valueForKey:@"index"], [self expectedAddressIndices]);
    for (NSUInteger i = 0; i < paths.count; i++) {
        BTIn *input = self.transaction.ins[i];
        XCTAssertNotEqual(input.prevOutSn, input.inSn);
        XCTAssertNotEqual([self expectedAddressIndices][i].unsignedIntValue, input.inSn);
        XCTAssertNotEqual([self expectedAddressIndices][i].unsignedIntValue, input.prevOutSn);
        NSData *expected = paths[i].intValue == EXTERNAL_ROOT_PATH ? [self.transaction getUnsignedInHashesForIn:input] :
            [self.transaction hashForSignatureWitness:input.inSn connectedScript:self.expectedKeys[i].getRedeemScript
                                                 type:[self.transaction getSigHashType] prevValue:self.transaction.previousValues[i].unsignedLongLongValue
                                       anyoneCanPay:NO coin:BTC];
        XCTAssertEqualObjects([(NSString *)transport.hashList[i] hexToData], expected,
                              @"Incorrect signing digest for input %lu, vout %u, path %@", (unsigned long)i, input.prevOutSn, paths[i]);
    }
}
- (NSArray<NSNumber *> *)expectedAddressIndices {
    NSMutableArray *result = [NSMutableArray array];
    for (NSUInteger i = 0; i < self.paths.count; i++) [result addObject:@[@19, @3, @41, @7, @28][i]];
    return result;
}
- (void)assertAssemblyForPaths:(NSArray<NSNumber *> *)paths {
    [self configurePaths:paths];
    self.transaction.isSegwitAddress = YES;
    HDRegressionReader *reader = [HDRegressionReader new];
    reader.fixturePresenter = [HDRegressionPresenter new];
    NSMutableArray<NSString *> *signatureAndPubkeyWitnesses = [NSMutableArray array];
    for (NSUInteger i = 0; i < paths.count; i++) {
        // Synthetic DER-shaped placeholder plus actual derived compressed public key. Not a valid signature.
        NSMutableData *placeholder = [NSMutableData dataWithBytes:(uint8_t[]){0x02,0x08,0x30,0x06,0x02,0x01,0x01,0x02,0x01,0x01} length:10];
        [placeholder appendBytes:(uint8_t[]){0x21} length:1];
        [placeholder appendData:self.expectedKeys[i].pubKey];
        [signatureAndPubkeyWitnesses addObject:[NSString hexWithData:placeholder]];
    }
    [self.controller handleResult:[BTQRCodeUtil joinedQRCode:signatureAndPubkeyWitnesses] byReader:reader];
    XCTAssertEqual(self.transaction.assembledScripts.count, paths.count);
    XCTAssertEqual(self.transaction.assembledWitnesses.count, paths.count);
    if (self.transaction.assembledScripts.count != paths.count || self.transaction.assembledWitnesses.count != paths.count) return;
    for (NSUInteger i = 0; i < paths.count; i++) {
        BOOL segwit = paths[i].intValue != EXTERNAL_ROOT_PATH;
        NSData *assembledScript = self.transaction.assembledScripts[i];
        NSData *witness = self.transaction.assembledWitnesses[i];
        if (!segwit) {
            XCTAssertEqualObjects(assembledScript, [signatureAndPubkeyWitnesses[i] hexToData]);
            XCTAssertEqualObjects(witness, [@"00" hexToData]);
            continue;
        }
        NSData *expectedWitnessProgram = [BTHDAccountUtil getRedeemScript:self.expectedKeys[i].pubKey];
        XCTAssertEqualObjects(assembledScript, expectedWitnessProgram,
                              @"Wrong redeem script for input %lu / address index %@", (unsigned long)i, [self expectedAddressIndices][i]);
        const uint8_t *program = expectedWitnessProgram.bytes;
        NSData *expectedScriptSig = self.transaction.previousOutputScripts[i];
        XCTAssertEqual(expectedWitnessProgram.length, (NSUInteger)23);
        XCTAssertEqual(program[0], 0x16);
        XCTAssertEqual(program[1], 0x00);
        XCTAssertEqual(program[2], 0x14);
        XCTAssertEqualObjects([NSData dataWithBytes:program + 3 length:20], [self.expectedKeys[i].pubKey hash160]);
        const uint8_t *expectedP2SH = expectedScriptSig.bytes;
        XCTAssertEqual(expectedScriptSig.length, (NSUInteger)23);
        XCTAssertEqual(expectedP2SH[0], 0xa9);
        XCTAssertEqual(expectedP2SH[1], 0x14);
        XCTAssertEqual(expectedP2SH[22], 0x87);
        XCTAssertEqual(assembledScript.length, (NSUInteger)23);
        if (assembledScript.length != 23) continue;
        XCTAssertEqual(((const uint8_t *)assembledScript.bytes)[0], 0x16);
        NSData *actualWitnessProgram = [assembledScript subdataWithRange:NSMakeRange(1, 22)];
        XCTAssertEqualObjects([NSData dataWithBytes:expectedP2SH + 2 length:20], actualWitnessProgram.hash160);
        // Parse the actual pushed witness stack and verify its pubkey matches the P2SH-wrapped witness program.
        XCTAssertEqual(witness.length, (NSUInteger)1 + 1 + 8 + 1 + self.expectedKeys[i].pubKey.length);
        if (witness.length != 11 + self.expectedKeys[i].pubKey.length) continue;
        XCTAssertEqual(((const uint8_t *)witness.bytes)[0], 0x02);
        XCTAssertEqual(((const uint8_t *)witness.bytes)[1], 0x08);
        XCTAssertEqual(((const uint8_t *)witness.bytes)[10], self.expectedKeys[i].pubKey.length);
        NSData *witnessPubKey = [witness subdataWithRange:NSMakeRange(11, self.expectedKeys[i].pubKey.length)];
        XCTAssertEqualObjects(witnessPubKey, self.expectedKeys[i].pubKey);
        XCTAssertEqualObjects(witness, [signatureAndPubkeyWitnesses[i] hexToData]);
        XCTAssertEqualObjects(witnessPubKey.hash160, [actualWitnessProgram subdataWithRange:NSMakeRange(2, 20)]);
    }
}
- (void)testPreSignExternalBIP49 { [self assertPreSignForPaths:@[@(EXTERNAL_BIP49_PATH)]]; }
- (void)testPreSignInternalBIP49 { [self assertPreSignForPaths:@[@(INTERNAL_BIP49_PATH)]]; }
- (void)testPreSignExternalThenInternal { [self assertPreSignForPaths:@[@(EXTERNAL_BIP49_PATH),@(INTERNAL_BIP49_PATH)]]; }
- (void)testPreSignInternalThenExternal { [self assertPreSignForPaths:@[@(INTERNAL_BIP49_PATH),@(EXTERNAL_BIP49_PATH)]]; }
- (void)testPreSignLegacyThenInternal { [self assertPreSignForPaths:@[@(EXTERNAL_ROOT_PATH),@(INTERNAL_BIP49_PATH)]]; }
- (void)testAssemblyExternalBIP49 { [self assertAssemblyForPaths:@[@(EXTERNAL_BIP49_PATH)]]; }
- (void)testAssemblyInternalBIP49 { [self assertAssemblyForPaths:@[@(INTERNAL_BIP49_PATH)]]; }
- (void)testAssemblyExternalThenInternal { [self assertAssemblyForPaths:@[@(EXTERNAL_BIP49_PATH),@(INTERNAL_BIP49_PATH)]]; }
- (void)testAssemblyInternalThenExternal { [self assertAssemblyForPaths:@[@(INTERNAL_BIP49_PATH),@(EXTERNAL_BIP49_PATH)]]; }
- (void)testAssemblyLegacyThenInternal { [self assertAssemblyForPaths:@[@(EXTERNAL_ROOT_PATH),@(INTERNAL_BIP49_PATH)]]; }
@end

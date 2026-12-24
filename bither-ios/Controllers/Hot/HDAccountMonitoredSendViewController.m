//
//  SendViewController.m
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

#import "HDAccountMonitoredSendViewController.h"
#import "StringUtil.h"
#import "UnitUtil.h"
#import "NSString+Base58.h"
#import "ScanQrCodeViewController.h"
#import "DialogProgressChangable.h"
#import "UserDefaultsUtil.h"
#import "UIViewController+PiShowBanner.h"
#import <Bitheri/BTIn.h>
#import <Bitheri/BTSettings.h>
#import <Bitheri/BTPeerManager.h>
#import <Bitheri/BTQRCodeUtil.h>
#import "PeerUtil.h"
#import "TransactionsUtil.h"
#import "CurrencyCalculatorLink.h"
#import "DialogSelectChangeAddress.h"
#import "DialogSendTxConfirm.h"
#import "DialogHDSendTxConfirm.h"
#import "ScanQrCodeTransportViewController.h"
#import "QrCodeViewController.h"
#import "QRCodeTxTransport.h"
#import "PushTxThirdParty.h"
#import "AddressTypeUtil.h"
#import "BTHDAccountUtil.h"
#import "DialogAlert.h"
#import "SendUtil.h"
#import "MinerFeeSettingViewController.h"

#define kBalanceFontSize (15)
#define kSendButtonQrIconSize (20)

@interface HDAccountMonitoredSendViewController () <UITextFieldDelegate, ScanQrCodeDelegate, DialogSendTxConfirmDelegate, MinerFeeSettingViewControllerDelegate> {
    DialogProgressChangable *dp;
}
@property(weak, nonatomic) IBOutlet UILabel *lblBalancePrefix;
@property(weak, nonatomic) IBOutlet UILabel *lblBalance;
@property(weak, nonatomic) IBOutlet UILabel *lblPayTo;
@property(weak, nonatomic) IBOutlet UITextField *tfAddress;
@property(weak, nonatomic) IBOutlet CurrencyCalculatorLink *amtLink;
@property(weak, nonatomic) IBOutlet UIButton *btnSend;
@property(weak, nonatomic) IBOutlet UIView *vTopBar;
@property (weak, nonatomic) IBOutlet UIButton *btnMinerFeeQuestion;
@property (weak, nonatomic) IBOutlet UIButton *btnMinerFee;
@property (weak, nonatomic) IBOutlet UILabel *lblMinerFeeTitle;
@property (weak, nonatomic) IBOutlet UILabel *lblMinerFee;

@property(assign, nonatomic) MinerFeeMode minerFeeMode;
@property(assign, nonatomic) uint64_t minerFeeBase;
@property BTTx *tx;

@end

@implementation HDAccountMonitoredSendViewController

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil {
    self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];
    if (self) {
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self configureBalance];
    self.tfAddress.background = [UIImage imageNamed:@"textfield_activated_holo_light"];
    self.amtLink.tfBtc.background = [UIImage imageNamed:@"textfield_activated_holo_light"];
    self.amtLink.tfCurrency.background = [UIImage imageNamed:@"textfield_activated_holo_light"];
    self.tfAddress.delegate = self;
    self.amtLink.delegate = self;
    [self configureTextField:self.tfAddress];
    if (self.toAddress) {
        self.tfAddress.text = self.toAddress;
        self.tfAddress.enabled = NO;
        if (self.amount > 0) {
            self.amtLink.amount = self.amount;
        }
    }
    dp = [[DialogProgressChangable alloc] initWithMessage:NSLocalizedString(@"Please wait…", nil)];
    dp.touchOutSideToDismiss = NO;
    [self check];
    self.lblMinerFeeTitle.text = NSLocalizedString(@"Miner Fee", nil);
    self.minerFeeMode = [BitherSetting getMinerFeeMode];
    self.minerFeeBase = [BitherSetting getMinerFeeBaseFromMinerFeeMode:_minerFeeMode];
    [self showMinerFee];
}

- (void)showMinerFee {
    NSString *minerFeeModeName = [BitherSetting getMinerFeeModeName:_minerFeeMode];
    if (_minerFeeMode != DynamicFee) {
        self.lblMinerFee.text = [[NSString alloc] initWithFormat:@"%@ %llusat/vB", minerFeeModeName, _minerFeeBase / 1000];
    } else {
        self.lblMinerFee.text = minerFeeModeName;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [BTSettings instance].feeBase = [[UserDefaultsUtil instance] getTransactionFeeMode];
    if (![[BTPeerManager instance] connected]) {
        [[PeerUtil instance] startPeer];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if ([StringUtil isEmpty:self.tfAddress.text]) {
        [self.tfAddress becomeFirstResponder];
    } else {
        [self.amtLink becomeFirstResponder];
    }
}

- (IBAction)btnMinerFeeClicked:(UIButton *)sender {
    MinerFeeSettingViewController *vcMinerFeeSetting = [[MinerFeeSettingViewController alloc] initWithDelegate:self curMinerFeeMode:_minerFeeMode curMinerFeeBase:_minerFeeBase];
    vcMinerFeeSetting.delegate = self;
    [self.navigationController pushViewController:vcMinerFeeSetting animated:true];
}

- (void)changeMinerFeeMode:(MinerFeeMode)minerFeeMode minerFeeBase:(uint64_t)minerFeeBase {
    self.minerFeeMode = minerFeeMode;
    self.minerFeeBase = minerFeeBase;
    [self showMinerFee];
}

- (IBAction)btnMinerFeeQuestionClicked:(UIButton *)sender {
    [self hideKeyboard];
    DialogAlert *dialogAlert = [[DialogAlert alloc] initWithConfirmMessage:NSLocalizedString(@"dynamic_miner_fee_des", nil) confirm:^{ }];
    dialogAlert.touchOutSideToDismiss = false;
    [dialogAlert showInWindow:self.view.window];
}

- (IBAction)sendPressed:(id)sender {
    if (![self checkValues]) {
        return;
    }
    [self hideKeyboard];
    __weak typeof(self) weakSelf = self;
    [dp showInWindow:self.view.window completion:^{
        [SendUtil sendWithMinerFeeMode:_minerFeeMode minerFeeBase:_minerFeeBase sendBlock:^(uint64_t int64) {
            [weakSelf beginSend:int64];
        } cancelBlock:^{
            [self->dp dismiss];
        }];
    }];
}

-(void)beginSend:(u_int64_t)dynamicFeeBase {
    NSString *toAddress = [self getToAddress];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        u_int64_t value = self.amtLink.amount;
        NSError *error;
        PathType path = [AddressTypeUtil getCurrentAddressInternalPathType];
        BTTx *tx = [self.address newTxToAddress:toAddress withAmount:value pathType:path dynamicFeeBase:dynamicFeeBase andError:&error];
        if (error) {
            NSString *msg = [TransactionsUtil getCompleteTxForError:error];
            [self showSendResult:msg dialog:self->dp];
        } else {
            if (!tx) {
                [self showSendResult:NSLocalizedString(@"Send failed.", nil) dialog:self->dp];
                return;
            }
            self.tx = tx;
            __block NSString *addressBlock = toAddress;
            dispatch_async(dispatch_get_main_queue(), ^{
                self.btnSend.enabled = NO;
                [self->dp dismissWithCompletion:^{
                    [self->dp changeToMessage:NSLocalizedString(@"Please wait…", nil)];
                    [[[DialogHDSendTxConfirm alloc] initWithTx:tx to:addressBlock delegate:self] showInWindow:self.view.window];
                }];
            });
        }
    });
}

// The cold-wallet flow supports only the wallet's fixed BTC transaction format.
static BOOL supportsColdSigning(BTTx *tx) {
    return tx.txVer == TX_VERSION && tx.txLockTime == TX_LOCKTIME;
}

- (BTBIP32Key *)segwitSigningKeyForAddress:(BTHDAccountAddress *)address {
    if (!address.isSegwit || address.index < 0) return nil;
    NSData *pub = address.pathType == INTERNAL_BIP49_PATH
            ? [self.address getInternalPub:address.pathType] : [self.address getExternalPub:address.pathType];
    if (pub.length != 65) return nil;
    BTBIP32Key *root = [[BTBIP32Key alloc] initWithMasterPubKey:pub];
    if (![root.key.publicKey isEqualToData:root.pubKey]) return nil;
    BTBIP32Key *key = [root deriveSoftened:address.index];
    return key.pubKey.length == 33 && [key.toSegwitAddress isEqualToString:address.address] ? key : nil;
}

// Witness signatures consist of two minimally encoded positive DER integers
// followed by the hash type. OpenSSL alone may accept trailing bytes.
static BOOL isCanonicalWitnessSignature(const uint8_t *signature, NSUInteger length) {
    if (length < 9 || length > 73 || signature[0] != 0x30 || signature[1] != length - 3 ||
            signature[length - 1] != SIG_HASH_ALL) return NO;
    NSUInteger offset = 2;
    for (int i = 0; i < 2; i++) {
        if (offset + 2 >= length - 1 || signature[offset] != 0x02) return NO;
        NSUInteger size = signature[offset + 1];
        offset += 2;
        if (!size || offset + size > length - 1 || (signature[offset] & 0x80)) return NO;
        if (size > 1 && !signature[offset] && !(signature[offset + 1] & 0x80)) return NO;
        offset += size;
    }
    return offset == length - 1;
}

// Only witnesses have an item count and require SIGHASH_ALL. A legacy input
// in a mixed transaction commits to the fields specified by its own signature.
- (BOOL)verifyColdSignature:(NSData *)reply forInput:(BTIn *)input segwitKey:(BTBIP32Key *)segwitKey {
    if (!supportsColdSigning(self.tx) || !input || input.inSn >= self.tx.ins.count ||
            self.tx.ins[input.inSn] != input) return NO;
    const uint8_t *bytes = reply.bytes;
    NSUInteger sigOffset = segwitKey ? 2 : 1;
    if (reply.length < sigOffset || (segwitKey && bytes[0] != 2)) return NO;
    NSUInteger sigLength = bytes[sigOffset - 1];
    NSUInteger keyOffset = sigOffset + sigLength;
    if (sigLength < 9 || sigLength > 73 || reply.length != keyOffset + 34 ||
            bytes[keyOffset] != 33) return NO;
    if (bytes[keyOffset + 1] != 0x02 && bytes[keyOffset + 1] != 0x03) return NO;
    NSData *pubKey = [reply subdataWithRange:NSMakeRange(keyOffset + 1, 33)];
    NSMutableData *script = [NSMutableData data];
    if (segwitKey) {
        if (![pubKey isEqualToData:segwitKey.pubKey] || !isCanonicalWitnessSignature(bytes + sigOffset, sigLength)) return NO;
        [script appendScriptPubKeyForAddress:segwitKey.toSegwitAddress];
    } else {
        [script appendScriptPubKeyForHash:pubKey.hash160];
    }
    if (![script isEqualToData:input.inScript]) return NO;

    NSData *hash;
    if (segwitKey) {
        hash = [self.tx getSegwitUnsignedInHashesForRedeemScript:segwitKey.getRedeemScript btIn:input];
    } else {
        uint8_t hashType = bytes[keyOffset - 1];
        @try {
            hash = [self.tx hashForSignature:input.inSn connectedScript:input.inScript sigHashType:hashType];
        } @catch (NSException *exception) {
            // Older Bitheri versions can raise a range exception for SIGHASH_NONE.
            if (![exception.name isEqualToString:NSRangeException]) @throw;
            return NO;
        }
    }
    NSData *signature = [reply subdataWithRange:NSMakeRange(sigOffset, sigLength - 1)];
    BTKey *key = segwitKey ? segwitKey.key : [BTKey keyWithPublicKey:pubKey];
    return hash.length == 32 && [key verify:hash signature:signature];
}

- (void)signingFailed {
    [self onSendTxCanceled];
    [self showAlertWithMessage:NSLocalizedString(@"Send failed.", nil)];
}

- (NSString *)signingAddressForTransaction:(BTTx *)tx addresses:(NSArray<BTHDAccountAddress *> *)addresses {
    if (!tx.ins.count || addresses.count != tx.ins.count) return nil;
    if (tx.outs.count != 1) {
        return [self.address addressForPath:[AddressTypeUtil getCurrentAddressInternalPathType]];
    }
    // A sweep has no change. Use the first input, as in the Android signing QR.
    NSString *sender = addresses.firstObject.address;
    if (!sender.isValidBitcoinAddress) return nil;
    NSMutableData *script = [NSMutableData data];
    [script appendScriptPubKeyForAddress:sender];
    BTIn *input = tx.ins.firstObject;
    return [script isEqualToData:input.inScript] ? sender : nil;
}

- (void)onSendTxConfirmed:(BTTx *)tx {
    if (tx != self.tx || !supportsColdSigning(tx) || !tx.ins.count) {
        [self signingFailed];
        return;
    }
    QrCodeViewController *qr = [self.storyboard instantiateViewControllerWithIdentifier:@"QrCode"];
    qr.qrCodeTitle = NSLocalizedString(@"Sign Transaction", nil);
    qr.qrCodeMsg = NSLocalizedString(@"Scan with Bither Cold", nil);
    qr.cancelWarning = NSLocalizedString(@"Give up signing?", nil);
    QRCodeTxTransport *txTrans = [[QRCodeTxTransport alloc] init];
    txTrans.fee = self.tx.feeForTransaction;
    txTrans.to = [tx amountSentTo:[self getToAddress]];
    txTrans.toAddress = self.tfAddress.text;
    NSMutableArray *array = [[NSMutableArray alloc] init];
    NSArray *addresses = [self.address getSigningAddressesForInputs:tx.ins];
    txTrans.myAddress = [self signingAddressForTransaction:tx addresses:addresses];
    if (!txTrans.myAddress.length) {
        [self signingFailed];
        return;
    }
    NSMutableArray *paths = [NSMutableArray new];
    for (int i = 0; i < addresses.count; i++) {
        BTHDAccountAddress *a = addresses[i];
        PathTypeIndex *path = [[PathTypeIndex alloc] init];
        path.index = a.index;
        path.pathType = a.pathType;
        [paths addObject:path];
        BTIn *btIn = tx.ins[i];
        if (path.isSegwit) {
            BTBIP32Key *key = [self segwitSigningKeyForAddress:a];
            if (!key) {
                [self signingFailed];
                return;
            }
            [array addObject:[NSString hexWithData:[tx getSegwitUnsignedInHashesForRedeemScript:key.getRedeemScript btIn:btIn]]];
            if (!tx.isSegwitAddress) {
                tx.isSegwitAddress = true;
            }
        } else {
            [array addObject:[NSString hexWithData:[tx getUnsignedInHashesForIn:btIn]]];
        }
    }
    txTrans.hashList = array;
    txTrans.pathTypeIndexes = paths;
    txTrans.txTransportType = TxTransportTypeColdHD;
    qr.content = [QRCodeTxTransport getPreSignString:txTrans];
    [qr setFinishAction:NSLocalizedString(@"Scan Bither Cold to sign", nil) target:self selector:@selector(scanBitherColdToSign)];
    [self.navigationController pushViewController:qr animated:YES];
}

- (void)onSendTxCanceled {
    self.btnSend.enabled = YES;
    self.tx = nil;
}

- (void)scanBitherColdToSign {
    self.btnSend.enabled = NO;
    ScanQrCodeTransportViewController *scan = [[ScanQrCodeTransportViewController alloc] initWithDelegate:self title:NSLocalizedString(@"Scan Bither Cold to sign", nil) pageName:NSLocalizedString(@"Signed TX QR Code", nil)];
    scan.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:scan animated:YES completion:^{
        [self.navigationController popToViewController:self animated:NO];
    }];
}

- (void)finalSend {
    [dp changeToMessage:NSLocalizedString(@"Please wait…", nil) completion:^{
        [self->dp showInWindow:self.view.window completion:^{
            BTTx *tx = self.tx;
            [[BTPeerManager instance] publishTransaction:tx completion:^(NSError *error) {
                if (!error) {
                    [[PushTxThirdParty instance] pushTx:tx];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self->dp dismissWithCompletion:^{
                            [self.navigationController popViewControllerAnimated:YES];
                            if (self.sendDelegate && [self.sendDelegate respondsToSelector:@selector(sendSuccessed:)]) {
                                [self.sendDelegate sendSuccessed:tx];
                            }
                        }];
                    });
                } else {
                    [self showSendResult:NSLocalizedString(@"Send failed.", nil) dialog:self->dp];
                }
            }];
        }];
    }];
}

- (void)showSendResult:(NSString *)msg dialog:(DialogProgressChangable *)dpc {
    dispatch_async(dispatch_get_main_queue(), ^{
        [dpc dismissWithCompletion:^{
            [self showAlertWithMessage:msg];
        }];
    });
}

- (void)showAlertWithMessage:(NSString *)msg {
    DialogAlert *dialogAlert = [[DialogAlert alloc] initWithConfirmMessage:msg confirm:^{ }];
    dialogAlert.touchOutSideToDismiss = false;
    [dialogAlert showInWindow:self.view.window];
    [self.view endEditing:true];
}

- (NSString *)getToAddress {
    return [StringUtil removeBlankSpaceString:self.tfAddress.text];
}

- (IBAction)scanPressed:(id)sender {
    ScanQrCodeViewController *scan = [[ScanQrCodeViewController alloc] initWithDelegate:self title:NSLocalizedString(@"Scan Bitcoin Address", nil) message:NSLocalizedString(@"Scan QR Code for Bitcoin address", nil)];
    scan.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:scan animated:YES completion:nil];
}

- (void)handleResult:(NSString *)result byReader:(ScanQrCodeViewController *)reader {
    if (![reader isKindOfClass:[ScanQrCodeTransportViewController class]]) {
        if ([StringUtil isTaprootAddressPrefix:result]) {
            [reader vibrate];
            [self dismissViewControllerAnimated:YES completion:^{
                [self showAlertWithMessage:NSLocalizedString(@"no_support_taproot_segwit_address", nil)];
            }];
            return;
        }
        BOOL isValidBitcoinAddress = result.isValidBitcoinAddress;
        BOOL isValidBitcoinBIP21Address = [StringUtil isValidBitcoinBIP21Address:result];
        if (isValidBitcoinAddress || isValidBitcoinBIP21Address) {
            [reader playSuccessSound];
            [reader vibrate];
            if (isValidBitcoinAddress) {
                if (!result.isBitcoinNewAddressPrefix) {
                    self.tfAddress.text = result;
                }
                [self dismissViewControllerAnimated:YES completion:^{
                    if (result.isBitcoinNewAddressPrefix) {
                        [self showAlertWithMessage:NSLocalizedString(@"cold_no_support_bc1_segwit_address", nil)];
                        return;
                    }
                    [self check];
                    [self.amtLink becomeFirstResponder];
                }];
            }
            if (isValidBitcoinBIP21Address) {
                self.tfAddress.text = [StringUtil getAddressFormBIP21Address:result];
                [self dismissViewControllerAnimated:YES completion:^{
                    [self check];
                    [self.amtLink becomeFirstResponder];
                }];
            }
        } else {
            [reader vibrate];
        }
    } else {
        [reader.presentingViewController dismissViewControllerAnimated:YES completion:^{
            self.btnSend.enabled = NO;
            NSArray *strs = [BTQRCodeUtil splitQRCode:result];
            BOOL success = supportsColdSigning(self.tx) && strs.count > 0 && strs.count == self.tx.ins.count;
            NSMutableArray *sigs = [[NSMutableArray alloc] init];
            if (success) {
                for (NSString *s in strs) {
                    NSData *d = [s hexToData];
                    if (!d.length || d.length * 2 != s.length) {
                        success = NO;
                        break;
                    }
                    [sigs addObject:d];
                }
            }
            if (success) {
                if (self.tx.isSegwitAddress) {
                    NSArray *signingAddresses = [self.address getSigningAddressesForInputs:self.tx.ins];
                    if (signingAddresses.count != sigs.count) {
                        [self signingFailed];
                        return;
                    }
                    NSMutableArray *signatures = [NSMutableArray arrayWithCapacity:signingAddresses.count];
                    NSMutableArray *witnesses = [NSMutableArray arrayWithCapacity:signingAddresses.count];
                    for (int i = 0; i < signingAddresses.count; i++) {
                        BTHDAccountAddress *a = signingAddresses[i];
                        BTBIP32Key *key = a.isSegwit ? [self segwitSigningKeyForAddress:a] : nil;
                        if ((a.isSegwit && !key) || ![self verifyColdSignature:sigs[i] forInput:self.tx.ins[i] segwitKey:key]) {
                            [self signingFailed];
                            return;
                        }
                        if (a.isSegwit) {
                            [signatures addObject:[BTHDAccountUtil getRedeemScript:key.pubKey]];
                            [witnesses addObject:sigs[i]];
                        } else {
                            [signatures addObject:sigs[i]];
                            NSMutableData *witness = [NSMutableData secureData];
                            [witness appendUInt8:0];
                            [witnesses addObject:witness];
                        }
                    }
                    self.tx.witnesses = witnesses;
                    success = [self.tx signWithSignatures:signatures];
                } else {
                    success = [TransactionsUtil signLegacyTransaction:self.tx withColdSignatures:sigs];
                }
            }
            if (success) {
                [self->dp showInWindow:self.view.window completion:^{
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                        [self finalSend];
                    });
                }];
            } else {
                [self signingFailed];
            }
        }];
    }
}

- (void)handleScanCancelByReader:(ScanQrCodeViewController *)reader {
    self.tx = nil;
    [self check];
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self check];
    });
    return YES;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.tfAddress) {
        [self.amtLink becomeFirstResponder];
    }
    if ([self.amtLink isLinked:textField]) {
        [self sendPressed:self.btnSend];
    }
    return YES;
}

- (BOOL)checkValues {
    NSString *toAddress = [self getToAddress];
    if ([StringUtil isTaprootAddressPrefix:toAddress]) {
        self.tfAddress.text = @"";
        [self showAlertWithMessage:NSLocalizedString(@"no_support_taproot_segwit_address", nil)];
        return NO;
    }
    BOOL validAddress = [toAddress isValidBitcoinAddress];
    if ([toAddress isBitcoinNewAddressPrefix]) {
        self.tfAddress.text = @"";
        [self showAlertWithMessage:NSLocalizedString(@"cold_no_support_bc1_segwit_address", nil)];
        return false;
    }
    int64_t amount = self.amtLink.amount;
    return validAddress && amount > 0;
}

- (void)check {
    self.btnSend.enabled = [self checkValues];
    if ([StringUtil compareString:[self getToAddress] compare:DONATE_ADDRESS]) {
        [self.btnSend setTitle:NSLocalizedString(@"Donate", nil) forState:UIControlStateNormal];
        self.lblPayTo.text = NSLocalizedString(@"Donate to developers", nil);
    } else {
        [self.btnSend setTitle:NSLocalizedString(@"Send", nil) forState:UIControlStateNormal];
        self.lblPayTo.text = NSLocalizedString(@"Pay to", nil);
    }
}

- (void)configureBalance {
    self.lblBalance.attributedText = [UnitUtil stringWithSymbolForAmount:self.address.balance withFontSize:kBalanceFontSize color:self.lblBalance.textColor];
}

- (void)hideKeyboard {
    [self.view endEditing:YES];
}

- (void)configureBalanceLabelWidth:(UILabel *)lbl {
    CGRect frame = lbl.frame;
    [lbl sizeToFit];
    frame.size.width = lbl.frame.size.width;
    lbl.frame = frame;
}

- (IBAction)backPressed:(id)sender {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)configureTextField:(UITextField *)tf {
    UIView *leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, tf.frame.size.height)];
    leftView.backgroundColor = [UIColor clearColor];
    UIView *rightView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, tf.frame.size.height)];
    rightView.backgroundColor = [UIColor clearColor];
    tf.leftView = leftView;
    tf.rightView = rightView;
    tf.leftViewMode = UITextFieldViewModeAlways;
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    UITouch *touch = touches.anyObject;
    if (touch.view != self.tfAddress && touch.view != self.amtLink.tfCurrency && touch.view != self.amtLink.tfBtc) {
        [self hideKeyboard];
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    UITouch *touch = touches.anyObject;
    if (touch.view != self.tfAddress && touch.view != self.amtLink.tfCurrency && touch.view != self.amtLink.tfBtc) {
        [self hideKeyboard];
    }
}

- (IBAction)topBarPressed:(id)sender {
    self.amtLink.amount = self.address.balance;
}
@end

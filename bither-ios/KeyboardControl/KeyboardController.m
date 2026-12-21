//
//  KeyboardController.m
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

#import "KeyboardController.h"

@implementation KeyboardController

- (id)initWithDelegate:(NSObject <KeyboardControllerDelegate> *)delegate {
    self = [super init];
    if (self) {
        self.delegate = delegate;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWasShown:) name:UIKeyboardWillShowNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWasShown:) name:UIKeyboardWillChangeFrameNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWasShown:) name:UIKeyboardWillHideNotification object:nil];
    }
    return self;
}

- (void)keyboardWasShown:(NSNotification *)aNotification {
    if (self.delegate && [self.delegate respondsToSelector:@selector(keyboardFrameChanged:)]) {
        NSDictionary *info = [aNotification userInfo];
        // Keyboard notifications use screen coordinates. Position the dialog in its superview.
        UIView *container = nil;
        if ([self.delegate isKindOfClass:UIView.class]) {
            container = ((UIView *)self.delegate).superview;
        } else if ([self.delegate isKindOfClass:UIViewController.class]) {
            container = ((UIViewController *)self.delegate).viewIfLoaded;
        }
        UIScreen *screen = container.window.windowScene.screen;
        if (!screen || ([aNotification.object isKindOfClass:UIScreen.class] && aNotification.object != screen)) return;
        CGRect frame = CGRectMake(0, CGRectGetMaxY(container.bounds), 0, 0);
        CGRect keyboard = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
        if (![aNotification.name isEqualToString:UIKeyboardWillHideNotification] && !CGRectIsEmpty(keyboard) && !CGRectIsInfinite(keyboard)) {
            CGRect overlap = CGRectIntersection(container.bounds, [container convertRect:keyboard fromCoordinateSpace:screen.coordinateSpace]);
            if (!CGRectIsEmpty(overlap)) frame = overlap;
        }
        double duration = 0;
        UIViewAnimationCurve curve = UIViewAnimationCurveEaseInOut;
        if ([info.allKeys containsObject:UIKeyboardAnimationDurationUserInfoKey]) {
            duration = [[info objectForKey:UIKeyboardAnimationDurationUserInfoKey] doubleValue];
        }
        if ([info.allKeys containsObject:UIKeyboardAnimationCurveUserInfoKey]) {
            curve = [[info objectForKey:UIKeyboardAnimationCurveUserInfoKey] integerValue];
        }
        [UIView beginAnimations:nil context:NULL];
        [UIView setAnimationBeginsFromCurrentState:YES];
        [UIView setAnimationCurve:curve];
        [UIView setAnimationDuration:duration];
        [self.delegate keyboardFrameChanged:frame];
        [UIView commitAnimations];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillShowNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillChangeFrameNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillHideNotification object:nil];
}

@end

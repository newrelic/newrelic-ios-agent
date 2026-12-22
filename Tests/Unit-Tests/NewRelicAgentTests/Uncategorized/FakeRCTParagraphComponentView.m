//
//  FakeRCTParagraphComponentView.m
//  Agent_Tests
//
//  Copyright © 2026 New Relic. All rights reserved.
//

#import <UIKit/UIKit.h>

// React Native's Fabric text view, which the tests find by name. Declared here rather than built
// at runtime so it's registered before any test runs: ReactNativeStyle looks the class up once
// and keeps the result. Pure Objective-C, unlike a Swift class, so `type(of:)` on a runtime
// subclass of it is that subclass (ReactNativeStyleTests reads `_layoutMetrics` off one).
@interface RCTParagraphComponentView : UIView
@property (nonatomic, copy) NSAttributedString *attributedText;
@end

@implementation RCTParagraphComponentView
@end

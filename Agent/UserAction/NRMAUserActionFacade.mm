//
//  NRMAUserActionFacade.m
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAUserActionFacade.h"
#import "NRMAAnalytics.h"

@interface NRMAUserActionFacade () {
    NRMAAnalytics * analyticsController;
}
@end

@implementation NRMAUserActionFacade

- (instancetype)initWithAnalyticsController:(NRMAAnalytics *)analytics {
    self = [super init];
    if (self) {
        analyticsController = analytics;
    }
    return self;
}

- (void)recordUserAction:(NRMAUserAction *)userAction {
    [analyticsController recordUserAction:userAction];
}

@end

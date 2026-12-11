//
//  NRMAExceptionHandlerStartupManager.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 4/5/17.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAExceptionHandlerStartupManager.h"
#import "NRMAExceptionHandlerManager.h"
#import "NRMAAnalytics.h"
#import "NRMACrashDataUploader.h"
#import "NRMAJSON.h"
#import "NRMAFlags.h"

@implementation NRMAExceptionHandlerStartupManager

- (void) startExceptionHandler:(NRMACrashDataUploader*)uploader {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        @synchronized (self) {
            // The crashed session's attributes and events come from its persisted manifest,
            // resolved by NRMACrashDataWriter.
            [NRMAExceptionHandlerManager startHandlerWithUploadManager:uploader];
        }
    });
}
@end

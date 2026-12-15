//
//  PersistentStore.m
//  Agent
//
//  Created by Steve Malsam on 9/6/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "PersistentEventStore.h"
#import "NRMAMobileEvent.h"
#import "NRMAInteractionEvent.h"
#import "NRMASessionEvent.h"
#import "NRMACustomEvent.h"
#import "NRMARequestEvent.h"
#import "NRMANetworkErrorEvent.h"
#import "NRMAUserActionEvent.h"

// Depricated by NREventPersistenceController.swift
@implementation PersistentEventStore

+ (NSDictionary *)getLastSessionEventsFromFilename:(NSString *)filename {
    NSError *error = nil;
    NSData *storedData = [NSData dataWithContentsOfFile:filename options:0 error:&error];
    if (storedData == nil) {
        return @{};
    }

    NSKeyedUnarchiver* unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:storedData error:&error];
    unarchiver.requiresSecureCoding = YES;
    NSDictionary* storedDictionary = [unarchiver decodeObjectOfClasses:[PersistentEventStore classList] forKey:NSKeyedArchiveRootObjectKey];
    return storedDictionary ?: @{};
}

+ (NSSet*) classList {
    NSSet *classList = [[NSSet alloc] initWithArray:@[ [NRMAPayload class],
        [NRMAInteractionEvent class],[NRMAMobileEvent class], [NRMASessionEvent class],[NRMACustomEvent class],[NRMARequestEvent class],[NRMANetworkErrorEvent class], [NRMAUserActionEvent class],
        [NSMutableDictionary class],[NSDictionary class],[NSString class],[NSNumber class]]];
    return classList;
}

@end

//
//  PersistentStore.h
//  Agent
//
//  Created by Steve Malsam on 9/6/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Read-only access to the archive files older agent versions wrote session attributes to
/// (`attributes.txt`, `privateAttributes.txt`). Only used by the one-time upgrade migration in
/// NRMASAM; nothing writes these files any more (NRSessionStore owns session attributes).
/// Depricated by NREventPersistenceController.swift
@interface PersistentEventStore : NSObject

+ (NSDictionary *)getLastSessionEventsFromFilename:(NSString *)filename;
+ (NSSet*) classList;
@end

NS_ASSUME_NONNULL_END

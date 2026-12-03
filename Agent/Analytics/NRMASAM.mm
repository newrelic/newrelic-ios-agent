//
//  NRMASAM.mm
//  NewRelicAgent
//
//  Created by Chris Dillard on 7/26/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMASAM.h"
#import "NRLogger.h"
#import "NewRelicInternalUtils.h"
#import "NRMABool.h"
#import "AttributeValidatorProtocol.h"
#import "Constants.h"
#import "NRMAAnalytics.h"
#import "NRMAJSON.h"
#import <NewRelic/NewRelic-Swift.h>

// Validates session attributes and delegates storage to NRSessionStore, which owns the live
// attributes (and persists them) -- there is deliberately no copy of them here.
@implementation NRMASAM {
    __nullable id<AttributeValidatorProtocol> attributeValidator;
}

- (id)initWithAttributeValidator:(__nullable id<AttributeValidatorProtocol>)validator {
    self = [super init];
    if (self) {
        attributeValidator = validator;

        // Restore the previous session's attributes from its manifest.
        NRPersistedSessionAttributes *persisted = [[NRSessionStore shared] latestSessionAttributes];
        for (NSString *key in persisted.publicAttributes) {
            [self setAttribute:key value:persisted.publicAttributes[key]];
        }
        for (NSString *key in persisted.privateAttributes) {
            [self setNRSessionAttribute:key value:persisted.privateAttributes[key]];
        }
    }
    return self;
}

- (BOOL) setLastInteraction:(NSString*)name {
    return [self setNRSessionAttribute:kNRMA_RA_lastInteraction value:name];
}

- (BOOL) setNRSessionAttribute:(NSString*)name value:(id)value {

    if([value isKindOfClass:[NRMABool class]]) {
        value = @(([(NRMABool*) value value]));
    }

    // Mirrors NSMutableDictionary semantics: a nil value removes the key.
    if (value == nil) {
        [[NRSessionStore shared] removeSessionAttributeNamed:name isPrivate:YES];
    } else {
        [[NRSessionStore shared] setSessionAttributeNamed:name value:value isPrivate:YES];
    }
    return YES;
}

- (BOOL) setSessionAttribute:(NSString*)name value:(id)value {
    return [self setAttribute:name value:value];
}

-  (BOOL) setAttribute:(NSString*)name value:(id)value {
    // We allow userId to be nil, so skip value validation in that case to prevent errant log.
    if ([name isEqualToString: kNRMA_Attrib_userId] && !value) {
        NRLOG_AGENT_VERBOSE(@"Successfully set userId to nil");
        return YES;
    }
    if (![self isValidAttributeName:name value:value]) {
        return NO;
    }

    if([value isKindOfClass:[NRMABool class]]) {
        value = @(([(NRMABool*) value value]));
    }

    if (![self storePublicAttribute:name transform:^id(id existing) { return value; }]) {
        return NO;
    }
    return YES;
}

- (BOOL) isValidAttributeName:(NSString*)name value:(id)value {
    BOOL validAttribute = [attributeValidator nameValidator:name];
    BOOL validValue = [attributeValidator valueValidator:value];
    if (!(validAttribute && validValue)) {
        NRLOG_AGENT_VERBOSE(@"Failed to create attribute named %@", name);
        return NO;
    }
    return YES;
}

// Atomic read-modify-write of a public attribute; refuses a *new* attribute at the limit.
- (BOOL) storePublicAttribute:(NSString*)name transform:(id (NS_NOESCAPE ^)(id _Nullable existing))transform {
    BOOL stored = [[NRSessionStore shared] updatePublicAttributeNamed:name
                                                             maxCount:kNRMA_Attrib_Max_Number_Attributes
                                                            transform:transform];
    return stored;
}

- (BOOL) setUserId:(NSString *)userId {
    return [self setSessionAttribute:kNRMA_Attrib_userId value:userId];
}

- (BOOL) removeSessionAttributeNamed:(NSString*)name {
    if ([[NRSessionStore shared] removeSessionAttributeNamed:name isPrivate:NO]) {
        return YES;
    }
    NRLOG_AGENT_VERBOSE(@"Failed to remove Session Attribute - it does not exist.");
    return NO;
}

- (BOOL) removeNRSessionAttributeNamed:(NSString*)name {
    if ([[NRSessionStore shared] removeSessionAttributeNamed:name isPrivate:YES]) {
        return YES;
    }
    NRLOG_AGENT_VERBOSE(@"Failed to remove Session Attribute - it does not exist.");
    return NO;
}

- (BOOL) removeAllSessionAttributes {
    [[NRSessionStore shared] removeAllSessionAttributes];
    return YES;
}

- (void) removeAllSessionAndPrivateAttributes {
    [[NRSessionStore shared] removeAllSessionAndPrivateAttributes];
}

- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number {
    // Validated like a new attribute: if it doesn't exist yet, the user meant to call
    // setAttribute.
    if (![self isValidAttributeName:name value:number]) {
        return NO;
    }

    return [self storePublicAttribute:name transform:^id(id existingValue) {
        if (!existingValue) {
            return number;
        }

        // cannot increment with non number values
        if (![NewRelicInternalUtils isInteger:number] && ![NewRelicInternalUtils isFloat:number]) {
            return nil;
        }

        // Cannot increment a non-number attribute
        if (![existingValue isKindOfClass:[NSNumber class]] ||
            (![NewRelicInternalUtils isInteger:existingValue] && ![NewRelicInternalUtils isFloat:existingValue])) {
            return nil;
        }

        if ([NewRelicInternalUtils isInteger:existingValue]) {
            return [NSNumber numberWithUnsignedLongLong:[existingValue unsignedLongLongValue] + [number unsignedLongLongValue]];
        }
        return [NSNumber numberWithDouble:[existingValue doubleValue] + [number doubleValue]];
    }];
}

// Includes Public and Private Attributes
- (NSString*) sessionAttributeJSONString {
    // Snapshot first, then serialize outside the store's lock.
    NSDictionary *snapshot = [[NRSessionStore shared] allSessionAttributes];

    // +isValidJSONObject: isn't instrumented by the method profiler (only
    // dataWithJSONObject:/JSONObjectWithData:/etc. are), so calling
    // NSJSONSerialization directly here is fine.
    if (![NSJSONSerialization isValidJSONObject:snapshot]) {
        return nil;
    }

    // NRMAJSON, not NSJSONSerialization directly: dataWithJSONObject:options:error:
    // is instrumented by the method profiler for app-interaction tracing, which
    // (via kNRMAStartAndEndTracingLock) previously could deadlock against the
    // TraceController calling back into setNRSessionAttribute. NRMAJSON bypasses
    // that instrumentation for the agent's own internal JSON usage.
    NSError *error;
    NSData *jsonData = [NRMAJSON dataWithJSONObject:snapshot options:0 error:&error];
    if (!jsonData) {
        NRLOG_AGENT_VERBOSE(@"Failed to create session attribute json w/ error = %@", error);
        return nil;
    }
    return [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
}

- (NSDictionary*) currentSessionAttributes {
    return [[NRSessionStore shared] allSessionAttributes];
}

- (NSDictionary*) currentPrivateAttributes {
    return [[NRSessionStore shared] privateSessionAttributes];
}

// One-time upgrade path: the pre-manifest versions kept attributes in two archive files.
// Import the last session from them (keyed by the sessionId they recorded, so a crash from
// that session still resolves), then delete both. Must run before anything reads last-session
// attributes.
+ (void) migrateLegacyAttributeFiles {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *publicPath = [NRMASAM attributeFilePath];
    NSString *privatePath = [NRMASAM privateAttributeFilePath];
    BOOL hasPublic = [fileManager fileExistsAtPath:publicPath];
    BOOL hasPrivate = [fileManager fileExistsAtPath:privatePath];
    if (!hasPublic && !hasPrivate) {
        return;
    }

    @try {
        NSDictionary *publicAttributes = hasPublic ? [PersistentEventStore getLastSessionEventsFromFilename:publicPath] : nil;
        NSDictionary *privateAttributes = hasPrivate ? [PersistentEventStore getLastSessionEventsFromFilename:privatePath] : nil;
        NSString *sessionId = privateAttributes[@"sessionId"];
        if ([sessionId isKindOfClass:[NSString class]] && sessionId.length > 0) {
            NSDate *modified = [[fileManager attributesOfItemAtPath:(hasPrivate ? privatePath : publicPath) error:nil] fileModificationDate];
            [[NRSessionStore shared] importLegacySessionWithSessionId:sessionId
                                                         lastUpdateMs:(int64_t)([(modified ?: [NSDate date]) timeIntervalSince1970] * 1000.0)
                                                    sessionAttributes:publicAttributes ?: @{}
                                                    privateAttributes:privateAttributes ?: @{}];
        }
    } @catch (NSException *e) {
        NRLOG_AGENT_ERROR(@"Failed to migrate legacy session attribute files: %@", e.reason);
    }

    [fileManager removeItemAtPath:publicPath error:nil];
    [fileManager removeItemAtPath:privatePath error:nil];
}

// Helpers

+(NSString*)attributeFilePath {
    return [NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file];
}
+(NSString*)privateAttributeFilePath {
    return [NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file_private];
}
@end

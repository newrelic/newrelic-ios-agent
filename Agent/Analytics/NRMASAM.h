//
//  NRMASAM.h
//  NewRelicAgent
//
//  Created by Chris Dillard on 7/26/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "BlockAttributeValidator.h"
#import "PersistentEventStore.h"

NS_ASSUME_NONNULL_BEGIN

@interface NRMASAM : NSObject

- (id)initWithAttributeValidator:(__nullable id<AttributeValidatorProtocol>) validator;

- (BOOL) setSessionAttribute:(NSString*)name value:(id)value;
- (BOOL) setNRSessionAttribute:(NSString*)name value:(id)value;

- (BOOL) incrementSessionAttribute:(NSString*)name value:(NSNumber*)number;
- (BOOL) setUserId:(NSString*)userId;
- (BOOL) removeSessionAttributeNamed:(NSString*)name;
- (BOOL) removeNRSessionAttributeNamed:(NSString*)name;
// Clears the user's (public) attributes only; the agent's private attributes stay.
- (BOOL) removeAllSessionAttributes;
// Clears public and private attributes. For shutdown.
- (void) removeAllSessionAndPrivateAttributes;

// Imports and deletes the pre-manifest attribute files. Call once at startup, before
// anything reads last-session attributes.
+ (void) migrateLegacyAttributeFiles;

- (NSString*) sessionAttributeJSONString;
- (BOOL) setLastInteraction:(NSString*)name;

// Private "NR" attributes only.
- (NSDictionary*) currentPrivateAttributes;

// Public and private attributes merged.
- (NSDictionary*) currentSessionAttributes;
@end

NS_ASSUME_NONNULL_END

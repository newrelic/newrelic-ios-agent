//
//  NRMASAMTest.mm
//  NewRelicAgent
//
//  Created by Chris Dillard on 7/26/23.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <XCTest/XCTest.h>
#import "NRMASAM.h"
#import "NRLogger.h"
#import "NewRelicInternalUtils.h"
#import "NRMAAnalytics.h"
#import "Constants.h"
#import "NRMABool.h"
#import "NRMAAttributeValidator.h"
#import <NewRelic/NewRelic-Swift.h>

@interface NRMASAMTest : XCTestCase
{
    NRMASAM *manager;
}
@end

@implementation NRMASAMTest

- (void)setUp {
    [super setUp];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if([fileManager fileExistsAtPath:[NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file]]) {
        [fileManager removeItemAtPath:[NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file] error:nil];
    }
    if([fileManager fileExistsAtPath:[NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file_private]]) {
        [fileManager removeItemAtPath:[NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kNRMA_Attrib_file_private] error:nil];
    }
    
   // [NRLogger setLogLevels:NRLogLevelDebug];

    // NRSessionStore.shared persists to the real store path, so start each test with no
    // live session and no manifests to restore from.
    [[NRSessionStore shared] resetLiveStateForTesting];
    [[NRSessionStore shared] deleteAllManifestsForTesting];

    manager = [self samTest];
}

- (void) tearDown {
    [manager removeAllSessionAttributes];
    [[NRSessionStore shared] resetLiveStateForTesting];
    [[NRSessionStore shared] deleteAllManifestsForTesting];
    [super tearDown];
}

- (NRMASAM*) samTest {
    return [[NRMASAM alloc] initWithAttributeValidator:[[BlockAttributeValidator alloc] initWithNameValidator:^BOOL(NSString *name) {
        if ([name length] == 0) {
            NRLOG_AGENT_ERROR(@"invalid attribute: name length = 0");
            return NO;
        }
        if ([name hasPrefix:@" "]) {
            NRLOG_AGENT_ERROR(@"invalid attribute: name prefix = \" \"");
            return NO;
        }
        // check if attribute name is reserved or attribute name matches reserved prefix.
        for (NSString* key in [NRMAAnalytics reservedKeywords]) {
            if ([key isEqualToString:name]) {
                NRLOG_AGENT_ERROR(@"invalid attribute: name disallowed");
                return NO;
            }
        }
        for (NSString* key in [NRMAAnalytics reservedPrefixes]) {
            if ([name hasPrefix:key])  {
                NRLOG_AGENT_ERROR(@"invalid attribute: name prefix disallowed");
                return false;
            }
        }
        // check if attribute name exceeds max length.
        if ([name length] > kNRMA_Attrib_Max_Name_Length) {
            NRLOG_AGENT_ERROR(@"invalid attribute: name length exceeds limit");
            return NO;
        }
        return YES;

    } valueValidator:^BOOL(id value) {
        if ([value isKindOfClass:[NSString class]]) {
            unsigned long length = [(NSString*)value length];
            if (length == 0) {
                NRLOG_AGENT_ERROR(@"invalid attribute: value length = 0");
                return NO;
            }
            else if (length >= kNRMA_Attrib_Max_Value_Size_Bytes) {
                NRLOG_AGENT_ERROR(@"invalid attribute: value exceeded maximum byte size exceeded");
                return NO;
            }
        }
        if (value == nil) {
            NRLOG_AGENT_ERROR(@"invalid attribute: value cannot be nil");
            return NO;
        }

        return true;
    } andEventTypeValidator:^BOOL(NSString *eventType) {
        return YES;
    }]];
}

- (void) testSetSessionAttribute {
    XCTAssertTrue([manager setSessionAttribute:@"blarg" value:@"blurg"], @"Failed to successfully set session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[@"blarg"] isEqualToString:@"blurg"]);
}

- (void) testSetSessionAttributeFail {
    XCTAssertFalse([manager setSessionAttribute:@"platform" value:@"blurg"], @"Failed to successfully find reserved key for session attribute");

    XCTAssertFalse([manager setSessionAttribute:@"nr.test" value:@"blurg"], @"Failed to successfully find reserved prefix key for session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertNil(decode[@"platform"]);
}

- (void) testSetNRSessionAttribute {
    XCTAssertTrue([manager setNRSessionAttribute:@"blarg" value:@"blurg"], @"Failed to successfully set session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[@"blarg"] isEqualToString:@"blurg"]);
}

- (void) testIncrementSessionAttribute {
    NSString* attribute = @"incrementableAttribute";
    XCTAssertTrue([manager setSessionAttribute:attribute value:@(1)], @"Failed to successfully set session attribute");
    [manager incrementSessionAttribute:attribute value:@(1)];

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[attribute] isEqual:@(2)]);
}

- (void) testIncrementSessionAttributeDiffTypes {
    NSString* attribute = @"incrementableAttribute";
    float initialValue = 1.2;

    XCTAssertTrue([manager setSessionAttribute:attribute value:@(initialValue)], @"Failed to successfully set session attribute");

    double incrementValue = 1.23;
    XCTAssertTrue([manager incrementSessionAttribute:attribute value:@(incrementValue)]);

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    float newValue =  [decode[attribute] floatValue];

    XCTAssertEqualWithAccuracy(newValue, 2.43, 0.01);
}

- (void) testSetUserId {
    NSString* attribute = @"userId";
    NSString* userIdValue = @"AUniqueId7";
    XCTAssertTrue([manager setUserId:userIdValue]);


    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[attribute] isEqualToString:userIdValue]);
}

- (void) testRemoveSessionAttributeNamed {
    NSString *attribute = @"blarg";
    XCTAssertTrue([manager setSessionAttribute:attribute value:@"blurg"], @"Failed to successfully set session attribute");
    NSString* attributes = [manager sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[attribute] isEqualToString:@"blurg"]);

    XCTAssertTrue([manager removeSessionAttributeNamed:attribute]);

    NSString* attributes2 = [manager sessionAttributeJSONString];
    NSDictionary* decode2 = [NSJSONSerialization JSONObjectWithData:[attributes2 dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
    XCTAssertNil(decode2[attribute],@"attribute not removed when it should have been.");
}

- (void) testRemoveAllSessionAttributes {
    NSString *attribute = @"blarg";
    NSString *attribute2 = @"blarg2";

    XCTAssertTrue([manager setSessionAttribute:attribute value:@"blurg"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setSessionAttribute:attribute2 value:@"blurg2"], @"Failed to successfully set session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];

    XCTAssertTrue([decode[attribute] isEqualToString:@"blurg"]);
    XCTAssertTrue([decode[attribute2] isEqualToString:@"blurg2"]);
    XCTAssertTrue([manager removeAllSessionAttributes]);

    NSString* attributes2 = [manager sessionAttributeJSONString];
    NSDictionary* decode2 = [NSJSONSerialization JSONObjectWithData:[attributes2 dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0
                                                              error:nil];
    XCTAssertEqual(decode2.count, 0, @"attributes not removed when they should have been.");
}

- (void) testSetNRSessionAttributesToMaxAndAddUserAttribute {

    for (int i = 0; i < kNRMA_Attrib_Max_Number_Attributes; i++) {
        NSString *newName = [NSString stringWithFormat:@"blarg%d",i];

        XCTAssertTrue([manager setNRSessionAttribute:newName value:@"blurg"], @"Failed to successfully set session attribute");
    }

    XCTAssertTrue([manager setSessionAttribute:@"userDefined" value:@"userDefinedValue"], @"Failed to successfully set session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertTrue([decode[@"blarg0"] isEqualToString:@"blurg"]);
    XCTAssertTrue([decode[@"userDefined"] isEqualToString:@"userDefinedValue"]);
}

- (void) testUpdatingExistingAttributeAtTheLimitStillSucceeds {
    for (int i = 0; i < kNRMA_Attrib_Max_Number_Attributes; i++) {
        NSString *name = [NSString stringWithFormat:@"userDefined%d", i];
        XCTAssertTrue([manager setSessionAttribute:name value:@"v"]);
    }
    XCTAssertFalse([manager setSessionAttribute:@"oneTooMany" value:@"v"]);
    XCTAssertTrue([manager setSessionAttribute:@"userDefined0" value:@"updated"], @"only *new* attributes are refused at the limit");
    XCTAssertEqualObjects([manager currentSessionAttributes][@"userDefined0"], @"updated");
}

- (void) testMaxUserAttributes {

    // Fill to max private session Attribute
    for (int i = 0; i < kNRMA_Attrib_Max_Number_Attributes; i++) {
        NSString *newName = [NSString stringWithFormat:@"blarg%d",i];

        XCTAssertTrue([manager setNRSessionAttribute:newName value:@"blurg"], @"Failed to successfully set session attribute");
    }

    for (int i = 0; i < kNRMA_Attrib_Max_Number_Attributes; i++) {
        NSString *newName = [NSString stringWithFormat:@"userDefined%d",i];

        XCTAssertTrue([manager setSessionAttribute:newName value:@"userDefinedValue"], @"Failed to successfully set session attribute");

    }
    XCTAssertFalse([manager setSessionAttribute:@"userDefined129" value:@"userDefinedValue"], @"Failed to fail when adding user defined session attribute which exceeds limit.");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];

    XCTAssertTrue([decode[@"userDefined0"] isEqualToString:@"userDefinedValue"]);
}

- (void) testClearLastSessionsAnalytics {
    NSString *attribute = @"blarg";
    NSString *attribute2 = @"blarg2";

    XCTAssertTrue([manager setSessionAttribute:attribute value:@"blurg"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setSessionAttribute:attribute2 value:@"blurg2"], @"Failed to successfully set session attribute");

    [manager removeAllSessionAttributes];
    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertEqual(decode.count, 0, @"Should have emptied session attributes.");


}

- (void)testPersistedSessionAnalytics {
    
    NSString *attribute = @"blarg";
    NSString *attribute2 = @"blarg2";
    NSString *attribute3 = @"privateBlarg3";
    NSString *attribute4 = @"Blarg4";
    NSString *attribute5 = @"privateBlarg5";

    // Attributes persist into the live session's manifest.
    [[NRSessionStore shared] writeSessionManifestWithSessionId:@"previous-session"
                                                   realAgentId:0
                                                sessionStartMs:1000
                                                    appVersion:@"1.0"];

    // Set attributes
    XCTAssertTrue([manager setSessionAttribute:attribute value:@"blurg"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setSessionAttribute:attribute2 value:@"blurg2"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setNRSessionAttribute:attribute3 value:@"blurg2"], @"Failed to successfully set private session attribute");
    
    NSString *attributes = [manager sessionAttributeJSONString];
    NSDictionary *decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    
    XCTAssertEqual(decode.count, 3);
    
    manager = nil;
    // Simulate a relaunch: the live session is gone, its manifest is the "last session".
    [[NRSessionStore shared] flushPendingSessionAttributes];
    [[NRSessionStore shared] resetLiveStateForTesting];

    NRPersistedSessionAttributes *lastSession = [[NRSessionStore shared] latestSessionAttributes];
    XCTAssertEqual(lastSession.publicAttributes.count + lastSession.privateAttributes.count, 3,
                   @"The last session's attributes should be readable from its manifest.");

    manager = [self samTest];

    XCTAssertTrue([manager setSessionAttribute:attribute4 value:@"blurg"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setNRSessionAttribute:attribute5 value:@"blurg2"], @"Failed to successfully set private session attribute");

    attributes = [manager sessionAttributeJSONString];
    decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];

    XCTAssertTrue([[decode allKeys] containsObject:attribute], @"Should have persisted and new attribute 1.");
    XCTAssertTrue([[decode allKeys] containsObject:attribute2], @"Should have persisted and new attribute 2.");
    XCTAssertTrue([[decode allKeys] containsObject:attribute3], @"Should have persisted and new private attribute 3.");
    XCTAssertTrue([[decode allKeys] containsObject:attribute4], @"Should have persisted and new attribute 4.");
    XCTAssertTrue([[decode allKeys] containsObject:attribute5], @"Should have persisted and new private attribute 5.");
}

- (void)testMigrateLegacyAttributeStoreRemovesStaleLegacyStoreFiles {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *storePath = [NewRelicInternalUtils getStorePath];
    NSArray *stale = @[@"eventsStore.txt", @"eventsStore.txt.bak", @"eventsDupStore.txt", @"eventsDupStore.txt.bak",
                       @"attributeDupStore.txt.bak"];
    // Not stale: the C++ controller still keeps a live store under this name.
    NSString *live = [storePath stringByAppendingPathComponent:@"persistentAttributeStore.txt"];
    for (NSString *name in stale) {
        XCTAssertTrue([@"x" writeToFile:[storePath stringByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    }
    XCTAssertTrue([@"x" writeToFile:live atomically:YES encoding:NSUTF8StringEncoding error:nil]);

    [NRMAAnalytics migrateLegacyAttributeStore];

    for (NSString *name in stale) {
        XCTAssertFalse([fileManager fileExistsAtPath:[storePath stringByAppendingPathComponent:name]], @"%@ should be removed", name);
    }
    XCTAssertTrue([fileManager fileExistsAtPath:live], @"the live persistent attribute store must be left alone");
    [fileManager removeItemAtPath:live error:nil];
}

- (void)testMigrateLegacyAttributeFilesImportsLastSessionAndDeletesFiles {
    NSString *publicPath = [NSString stringWithFormat:@"%@/%@", [NewRelicInternalUtils getStorePath], kNRMA_Attrib_file];
    NSString *privatePath = [NSString stringWithFormat:@"%@/%@", [NewRelicInternalUtils getStorePath], kNRMA_Attrib_file_private];
    NSData *publicData = [NSKeyedArchiver archivedDataWithRootObject:@{@"legacyPublic": @"x"} requiringSecureCoding:YES error:nil];
    NSData *privateData = [NSKeyedArchiver archivedDataWithRootObject:@{@"sessionId": @"legacy-session", @"legacyPrivate": @"y"} requiringSecureCoding:YES error:nil];
    XCTAssertTrue([publicData writeToFile:publicPath atomically:YES]);
    XCTAssertTrue([privateData writeToFile:privatePath atomically:YES]);

    [NRMASAM migrateLegacyAttributeFiles];

    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:publicPath]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:privatePath]);
    NSDictionary *migrated = [[NRSessionStore shared] attributesForSessionId:@"legacy-session"];
    XCTAssertEqualObjects(migrated[@"legacyPublic"], @"x");
    XCTAssertEqualObjects(migrated[@"legacyPrivate"], @"y");

    NRMASAM *restored = [self samTest];
    XCTAssertEqualObjects([restored currentSessionAttributes][@"legacyPublic"], @"x");
    XCTAssertEqualObjects([restored currentPrivateAttributes][@"legacyPrivate"], @"y");
}

- (void) testClearPersistedSessionAnalytics {
    NSString *attribute = @"blarg";
    NSString *attribute2 = @"blarg2";

    NSString *attribute3 = @"privateBlarg3";

    XCTAssertTrue([manager setSessionAttribute:attribute value:@"blurg"], @"Failed to successfully set session attribute");
    XCTAssertTrue([manager setSessionAttribute:attribute2 value:@"blurg2"], @"Failed to successfully set session attribute");

    XCTAssertTrue([manager setNRSessionAttribute:attribute3 value:@"blurg2"], @"Failed to successfully set private session attribute");


    [manager removeAllSessionAndPrivateAttributes];
    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    XCTAssertEqual(decode.count, 0, @"Should have emptied session attributes.");
}

- (void) testRemoveAllSessionAttributesKeepsAgentAttributes {
    NRMASAM *manager = [self samTest];
    XCTAssertTrue([manager setSessionAttribute:@"userAttr" value:@"v"]);
    XCTAssertTrue([manager setNRSessionAttribute:@"sessionId" value:@"abc"]);
    XCTAssertTrue([manager setNRSessionAttribute:@"osName" value:@"iOS"]);

    XCTAssertTrue([manager removeAllSessionAttributes]);

    NSDictionary *all = [manager currentSessionAttributes];
    XCTAssertNil(all[@"userAttr"]);
    XCTAssertEqualObjects(all[@"sessionId"], @"abc");
    XCTAssertEqualObjects(all[@"osName"], @"iOS");
    XCTAssertEqualObjects([manager currentPrivateAttributes][@"osName"], @"iOS");
}

-(void) testSetSessionAttributeNameFailed {

    // Test Invalid Attribute Name cases.
    XCTAssertFalse([manager setSessionAttribute:@"" value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");
    XCTAssertFalse([manager setSessionAttribute:@"  x" value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");
    XCTAssertFalse([manager setSessionAttribute:@"  " value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");

    XCTAssertFalse([manager setSessionAttribute:@"newRelictest" value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");
    XCTAssertFalse([manager setSessionAttribute:@"nr.test" value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");

    // Test Max Attribute Length
    NSString *validAttributeName =  [@"" stringByPaddingToLength:kNRMA_Attrib_Max_Name_Length withString:@"x" startingAtIndex:0];
    XCTAssertTrue([manager setSessionAttribute:validAttributeName value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");

    NSString *invalidAttributeName =  [@"" stringByPaddingToLength:kNRMA_Attrib_Max_Name_Length+1 withString:@"x" startingAtIndex:0];
    XCTAssertFalse([manager setSessionAttribute:invalidAttributeName value:@"blurg"], @"Failed to successfully fail when setting invalid name for session attribute");


    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    // valid attrib was added
    XCTAssertEqual(decode.count, 1);

}

-(void) testSetSessionAttributeValueFailed {

    // Test Invalid Attribute Value cases.
    XCTAssertFalse([manager setSessionAttribute:@"blarg" value:@""], @"Failed to successfully fail when setting invalid value for session attribute");

    // Test Max Attribute Length

    NSString *validValue =  [@"" stringByPaddingToLength:4095 withString:@"x" startingAtIndex:0];
    XCTAssertTrue([manager setSessionAttribute:@"blarg" value:validValue], @"Failed to successfully fail when setting invalid name for session attribute");

    NSString *invalidValue =  [@"" stringByPaddingToLength:4096 withString:@"x" startingAtIndex:0];
    XCTAssertFalse([manager setSessionAttribute:@"blarg" value:invalidValue], @"Failed to successfully fail when setting invalid name for session attribute");

    XCTAssertFalse([manager setSessionAttribute:@"blarg" value:nil], @"Failed to successfully fail when setting invalid name for session attribute");

    NSString* attributes = [manager sessionAttributeJSONString];

    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    // valid attrib was added
    XCTAssertEqual(decode.count, 1);

}

- (NRMASAM *)samWithProductionValidator {
    return [[NRMASAM alloc] initWithAttributeValidator:[[NRMAAttributeValidator alloc] init]];
}

- (void)testSetSessionAttributeWithArrayFails {
    NRMASAM *sam = [self samWithProductionValidator];
    NSArray *arrayValue = @[@"one", @"two"];
    XCTAssertFalse([sam setSessionAttribute:@"arrayAttr" value:arrayValue],
                   @"Should reject NSArray as a session attribute value");
}

- (void)testSetSessionAttributeWithDictionaryFails {
    NRMASAM *sam = [self samWithProductionValidator];
    NSDictionary *dictValue = @{@"key": @"value"};
    XCTAssertFalse([sam setSessionAttribute:@"dictAttr" value:dictValue],
                   @"Should reject NSDictionary as a session attribute value");
}

- (void)testIncrementIntegerValueWithDouble {
    NSString *attribute = @"incrementableAttribute";
    unsigned long long initialIntegerValue = 24;

    XCTAssertTrue([manager setSessionAttribute:attribute value:@(initialIntegerValue)], @"Failed to successfully set session attribute");

    double incrementValue = 1.23;
    XCTAssertTrue([manager incrementSessionAttribute:attribute value:@(incrementValue)]);

    NSString* attributes = [manager sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    unsigned long long newValue =  [decode[attribute] unsignedLongLongValue];

    XCTAssertEqualWithAccuracy(newValue, 25, 0.01);
}

- (void)testIncrementDoubleValueWithInteger {
    NSString *attribute = @"incrementableAttribute";
    double initialDoubleValue = 1.2;

    XCTAssertTrue([manager setSessionAttribute:attribute value:@(initialDoubleValue)], @"Failed to successfully set session attribute");

    unsigned long long incrementValue = 3;
    [manager incrementSessionAttribute:attribute value:@(incrementValue)];

    NSString* attributes = [manager sessionAttributeJSONString];
    NSDictionary* decode = [NSJSONSerialization JSONObjectWithData:[attributes dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0
                                                             error:nil];
    double newValue =  [decode[attribute] doubleValue];

    XCTAssertEqualWithAccuracy(newValue, 4.2, 0.01);
}

- (void)testCantIncrementStrings {
    NSString *attribute = @"unincrementableAttribute";

    XCTAssertTrue([manager setSessionAttribute:attribute value:@"Should not be incremented"], @"Failed to successfully set session attribute");

    XCTAssertFalse([manager incrementSessionAttribute:attribute value:@(20)]);
}

- (void)testCantIncrementBool {
    NSString *attribute = @"unincrementableAttribute";
    NRMABool *initialValue = [[NRMABool alloc] initWithBOOL:NO];

    XCTAssertTrue([manager setSessionAttribute:attribute value:initialValue], @"Failed to successfully set session attribute");

    XCTAssertFalse([manager incrementSessionAttribute:attribute value:@(20)]);
}

- (void)testCantAddNonNumberToNumber {
    NSString *attribute = @"incrementableAttributeBadValue";

    double initialDoubleValue = 1.2;

    XCTAssertTrue([manager setSessionAttribute:attribute value:@(initialDoubleValue)], @"Failed to successfully set session attribute");

    XCTAssertFalse([manager incrementSessionAttribute:attribute value:[NSNumber numberWithBool:YES]]);
}

- (void)testCurrentSessionAttributesIncludesBothPublicAndPrivateAttributes {
    XCTAssertTrue([manager setSessionAttribute:@"userId" value:@"abc-123"], @"Failed to successfully set public session attribute");
    XCTAssertTrue([manager setNRSessionAttribute:@"osVersion" value:@"18.0"], @"Failed to successfully set private session attribute");

    NSDictionary *sessionAttributes = [manager currentSessionAttributes];

    XCTAssertEqualObjects(sessionAttributes[@"userId"], @"abc-123");
    XCTAssertEqualObjects(sessionAttributes[@"osVersion"], @"18.0");
}

@end

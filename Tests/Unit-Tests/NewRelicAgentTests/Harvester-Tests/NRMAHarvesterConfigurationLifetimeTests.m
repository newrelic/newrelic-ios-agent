//
//  NRMAHarvesterConfigurationLifetimeTests.m
//  NewRelicAgent
//
//  Copyright © 2026 New Relic. All rights reserved.
//
//  Regression coverage for the crash reported at -[NRMAHarvester transitionToConnected:].
//
//  NRMAHarvesterConfiguration used to declare its object-typed properties as `assign`,
//  which under ARC means unsafe_unretained: the setter stored a raw pointer into the
//  autoreleased dictionary it was parsed from. The configuration object itself is held
//  in a strong ivar that long outlives that pool, so once the pool drained every read of
//  encoding_key / request_header_map / log_reporting_level / session_replay_mode was a
//  use-after-free, surfacing as SIGSEGV inside objc_msgSend.
//
//  Each test below parses inside an explicit @autoreleasepool and reads only after the
//  pool has drained. Run with NSZombieEnabled=YES (or MallocScribble=1) to make a
//  regression abort loudly instead of silently reading recycled memory.
//

#import <XCTest/XCTest.h>
#import <stdatomic.h>
#import "NRMAHarvesterConfiguration.h"
#import "NRAgentTestBase.h"
#import "NRMAHarvester.h"
#import "NRMAHarvestController.h"
#import "NRMAHTTPUtilities.h"
#import "NRMANetworkFacade.h"
#import "NRMAAgentConfiguration.h"
#import "NRMAAppToken.h"
#import "NRMADataToken.h"

@interface NRMAHarvesterConfigurationLifetimeTests : NRMAAgentTestBase
@end

@implementation NRMAHarvesterConfigurationLifetimeTests

// Builds the config from a freshly parsed JSON graph, mirroring
// -[NRMAHarvester configureFromCollector:]. Every string here is heap allocated by
// NSJSONSerialization rather than being a compile-time constant, so it is genuinely
// deallocated when the pool drains -- a literal would mask the bug.
- (NRMAHarvesterConfiguration *) configurationFromJSON:(NSString *)json
{
    NRMAHarvesterConfiguration *configuration = nil;

    @autoreleasepool {
        NSError *error = nil;
        NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                              options:0
                                                                error:&error];
        XCTAssertNil(error, @"test payload must be valid JSON");
        XCTAssertNotNil(parsed);

        configuration = [[NRMAHarvesterConfiguration alloc] initWithDictionary:parsed];
    }

    return configuration;
}

- (NSString *) fullCollectorPayload
{
    return @"{"
            "\"application_token\":\"AA1234567890abcdef\","
            "\"data_token\":[1234,5678],"
            "\"account_id\":190,"
            "\"cross_process_id\":\"12345#67890\","
            "\"encoding_key\":\"d67afc830dab717fd163bfcb0b8b88423e9a1a3b\","
            "\"entity_guid\":\"MTAxfEFQTXxBUFB8MQ\","
            "\"trusted_account_key\":\"190\","
            "\"request_headers_map\":{\"X-Trace-Id\":\"abc123\",\"X-Tenant\":\"au\"},"
            "\"configuration\":{"
                "\"logs\":{\"enabled\":true,\"level\":\"DEBUG\",\"sampling_rate\":100},"
                "\"session_replay\":{\"enabled\":true,\"mode\":\"custom\",\"sampling_rate\":50,\"error_sampling_rate\":25}"
            "}"
            "}";
}

#pragma mark - Lifetime

// The core regression test: the exact read that crashed, performed after the pool drain.
- (void) testCollectorConfigurationOutlivesItsParseDictionary
{
    NRMAHarvesterConfiguration *configuration = [self configurationFromJSON:[self fullCollectorPayload]];
    XCTAssertNotNil(configuration);

    // -[NRMAHarvester configureHarvester:] reads request_header_map here.
    XCTAssertEqualObjects(configuration.request_header_map[@"X-Trace-Id"], @"abc123");
    XCTAssertEqualObjects(configuration.request_header_map[@"X-Tenant"], @"au");
    XCTAssertEqual(configuration.request_header_map.count, 2u);

    // -[NRMAHarvester connected] reads log_reporting_level on every harvest cycle.
    XCTAssertEqualObjects(configuration.log_reporting_level, @"DEBUG");

    // ViewDetails.swift reads session_replay_mode on every captured view.
    XCTAssertEqualObjects(configuration.session_replay_mode, @"custom");

    XCTAssertEqualObjects(configuration.encoding_key, @"d67afc830dab717fd163bfcb0b8b88423e9a1a3b");
}

// The stored-configuration path: NSUserDefaults hands back an autoreleased graph, and the
// config built from it is retained across harvest cycles by -[NRMAHarvester init].
- (void) testStoredConfigurationOutlivesItsUserDefaultsDictionary
{
    NSString *key = @"com.newrelic.tests.harvesterConfigurationLifetime";
    NRMAHarvesterConfiguration *configuration = nil;

    @autoreleasepool {
        NRMAHarvesterConfiguration *source = [self configurationFromJSON:[self fullCollectorPayload]];
        [[NSUserDefaults standardUserDefaults] setObject:[source asDictionary] forKey:key];
    }

    @autoreleasepool {
        id stored = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        XCTAssertTrue([stored isKindOfClass:[NSDictionary class]]);
        configuration = [[NRMAHarvesterConfiguration alloc] initWithDictionary:(NSDictionary *)stored];
    }

    XCTAssertEqualObjects(configuration.request_header_map[@"X-Trace-Id"], @"abc123");
    XCTAssertEqualObjects(configuration.log_reporting_level, @"DEBUG");
    XCTAssertEqualObjects(configuration.session_replay_mode, @"custom");
    XCTAssertEqualObjects(configuration.encoding_key, @"d67afc830dab717fd163bfcb0b8b88423e9a1a3b");

    [[NSUserDefaults standardUserDefaults] removeObjectForKey:key];
}

// SessionReplayCustomMaskingRule had the same four unretained properties, and its rules
// are held for the whole session in session_replay_customRules.
- (void) testCustomMaskingRulesOutliveTheirParseDictionary
{
    NRMAHarvesterConfiguration *configuration = [self configurationFromJSON:
        @"{"
         "\"data_token\":[1234,5678],"
         "\"account_id\":190,"
         "\"configuration\":{\"session_replay\":{\"enabled\":true,\"mode\":\"custom\","
             "\"custom_masking_rules\":["
                 "{\"identifier\":\"tag\",\"name\":[\"password_field\"],\"operator\":\"equals\",\"type\":\"mask\"}"
             "]}}"
         "}"];
    XCTAssertNotNil(configuration);

    XCTAssertEqual(configuration.session_replay_customRules.count, 1u);
    SessionReplayCustomMaskingRule *rule = configuration.session_replay_customRules.firstObject;
    XCTAssertNotNil(rule);

    XCTAssertEqualObjects(rule.identifier, @"tag");
    XCTAssertEqualObjects(rule.type, @"mask");
    XCTAssertEqualObjects(rule.operatorName, @"equals");
    XCTAssertEqualObjects(rule.name, (@[@"password_field"]));
}

// A `copy` property must snapshot, not alias: mutating the caller's container afterwards
// must not change what the configuration reports.
- (void) testRequestHeaderMapIsSnapshotNotAliased
{
    NRMAHarvesterConfiguration *configuration = [[NRMAHarvesterConfiguration alloc] init];

    NSMutableDictionary *headers = [NSMutableDictionary dictionaryWithObject:@"abc123" forKey:@"X-Trace-Id"];
    configuration.request_header_map = headers;
    [headers setObject:@"leaked" forKey:@"X-Added-Later"];

    XCTAssertEqual(configuration.request_header_map.count, 1u);
    XCTAssertNil(configuration.request_header_map[@"X-Added-Later"]);
}

#pragma mark - Comparison correctness

// request_header_map equality was a raw pointer comparison, so two configurations
// carrying identical headers compared unequal and forced needless reconnects.
- (void) testConfigurationsWithEqualHeaderMapsAreEqual
{
    NRMAHarvesterConfiguration *a = [self configurationFromJSON:[self fullCollectorPayload]];
    NRMAHarvesterConfiguration *b = [self configurationFromJSON:[self fullCollectorPayload]];

    XCTAssertNotEqual(a.request_header_map, b.request_header_map, @"must be distinct objects for this test to mean anything");
    XCTAssertEqualObjects(a, b);
    XCTAssertEqual(a.hash, b.hash);
}

#pragma mark - Default masking mode

- (NSString *) defaultModePayloadWithNonDefaultMasking
{
    return @"{"
            "\"data_token\":[1234,5678],"
            "\"account_id\":190,"
            "\"configuration\":{\"session_replay\":{\"enabled\":true,\"mode\":\"default\","
                "\"mask_application_text\":false,\"mask_user_input_text\":false,"
                "\"mask_all_images\":false,\"mask_all_user_touches\":true}}"
            "}";
}

// The default-mode override was gated on a pointer comparison against
// SessionReplayMaskingModeDefault, which a collector-supplied "default" never matches,
// so the collector's booleans leaked through instead of the documented defaults.
- (void) testCollectorDefaultModeAppliesDefaultMasking
{
    NRMAHarvesterConfiguration *configuration = [self configurationFromJSON:[self defaultModePayloadWithNonDefaultMasking]];

    XCTAssertEqualObjects(configuration.session_replay_mode, SessionReplayMaskingModeDefault);
    XCTAssertNotEqual(configuration.session_replay_mode, SessionReplayMaskingModeDefault, @"must be a distinct instance for this test to mean anything");
    XCTAssertTrue(configuration.session_replay_maskApplicationText);
    XCTAssertTrue(configuration.session_replay_maskUserInputText);
    XCTAssertTrue(configuration.session_replay_maskAllImages);
    XCTAssertFalse(configuration.session_replay_maskAllUserTouches);
}

// Custom mode must keep honouring the collector's booleans.
- (void) testCollectorCustomModeKeepsCollectorMasking
{
    NRMAHarvesterConfiguration *configuration = [self configurationFromJSON:
        [[self defaultModePayloadWithNonDefaultMasking] stringByReplacingOccurrencesOfString:@"\"mode\":\"default\""
                                                                                 withString:@"\"mode\":\"custom\""]];

    XCTAssertEqualObjects(configuration.session_replay_mode, SessionReplayMaskingModeCustom);
    XCTAssertFalse(configuration.session_replay_maskApplicationText);
    XCTAssertFalse(configuration.session_replay_maskUserInputText);
    XCTAssertFalse(configuration.session_replay_maskAllImages);
    XCTAssertTrue(configuration.session_replay_maskAllUserTouches);
}

#pragma mark - Session replay auto_start (NR-527701)

- (NRMAHarvesterConfiguration *) configurationWithSessionReplayFields:(NSString *)fields
{
    return [self configurationFromJSON:[NSString stringWithFormat:@"{"
            "\"data_token\":[1234,5678],"
            "\"account_id\":190,"
            "\"configuration\":{\"session_replay\":{\"enabled\":true,\"sampling_rate\":100%@}}"
            "}", fields]];
}

- (void) testAutoStartIsReadFromTheSessionReplayBlock
{
    XCTAssertFalse([self configurationWithSessionReplayFields:@",\"auto_start\":false"].session_replay_auto_start);
    XCTAssertTrue([self configurationWithSessionReplayFields:@",\"auto_start\":true"].session_replay_auto_start);
}

- (void) testAbsentOrNullAutoStartKeepsAutomaticStart
{
    XCTAssertTrue([self configurationWithSessionReplayFields:@""].session_replay_auto_start);
    XCTAssertTrue([self configurationWithSessionReplayFields:@",\"auto_start\":null"].session_replay_auto_start);
    XCTAssertTrue([self configurationFromJSON:@"{\"data_token\":[1234,5678],\"account_id\":190}"].session_replay_auto_start,
                  @"no session_replay block at all");
}

- (void) testAutoStartDefaultsToTrue
{
    XCTAssertTrue([[NRMAHarvesterConfiguration alloc] init].session_replay_auto_start);
    XCTAssertTrue(((NRMAHarvesterConfiguration *)[NRMAHarvesterConfiguration defaultHarvesterConfiguration]).session_replay_auto_start);
}

// The stored configuration drives the start at the next launch, before /connect returns.
- (void) testAutoStartFalseSurvivesTheStoredConfiguration
{
    NRMAHarvesterConfiguration *source = [self configurationWithSessionReplayFields:@",\"auto_start\":false"];

    NSDictionary *stored = [source asDictionary];
    XCTAssertEqualObjects(stored[kNRMA_CONFIG_KEY][kNRMA_SESSION_REPLAY_CONFIG_KEY][kNRMA_SESSION_REPLAY_CONFIG_AUTO_START_KEY], @NO);

    NRMAHarvesterConfiguration *restored = [[NRMAHarvesterConfiguration alloc] initWithDictionary:stored];
    XCTAssertFalse(restored.session_replay_auto_start);
    XCTAssertEqualObjects(restored, source);
}

- (void) testAutoStartTakesPartInEquality
{
    NRMAHarvesterConfiguration *on = [self configurationWithSessionReplayFields:@",\"auto_start\":true"];
    NRMAHarvesterConfiguration *off = [self configurationWithSessionReplayFields:@",\"auto_start\":false"];

    XCTAssertNotEqualObjects(on, off);
    XCTAssertEqualObjects(on, [self configurationWithSessionReplayFields:@""]);
}

@end

#pragma mark - Concurrent replacement

//  Regression coverage for NR-647662: addCrossProcessIdentifier: reads the configuration on
//  request threads while the harvest thread replaces it or clears its cross_process_id.

static NSString* const kNRMARaceTestAppToken = @"APP_TOKEN";
static const NSTimeInterval kNRMARaceTestDuration = 5;

static atomic_bool sNRMARaceTestFinished;
static atomic_ulong sNRMARaceTestReads;
static atomic_ulong sNRMARaceTestBadHeaders;

@interface NRMAHarvester (ConfigurationRaceTests)
- (void) disconnected;
- (void) transitionToConnected:(NRMAHarvesterConfiguration*)configuration;
@end

@interface NRMAHarvestController (ConfigurationRaceTests)
- (void) setHarvester:(NRMAHarvester*)harvester;
@end

// Returns a fresh configuration on every fetch and skips persistence and the network.
@interface NRMAConfigurationReplacingHarvester : NRMAHarvester
@end

@implementation NRMAConfigurationReplacingHarvester

- (NRMAHarvesterConfiguration*) fetchHarvestConfiguration
{
    NRMAHarvesterConfiguration* configuration = [[NRMAHarvesterConfiguration alloc] init];
    configuration.application_token = kNRMARaceTestAppToken;
    configuration.account_id = 190;
    configuration.application_id = 36920;
    configuration.data_token = [[NRMADataToken alloc] init];
    configuration.data_token.clusterAgentId = 36920;
    configuration.data_token.realAgentId = 36921;
    // Too long for a tagged pointer, so clearing it frees it.
    configuration.cross_process_id = [NSString stringWithFormat:@"190#%u-cross-process-id-%u", arc4random(), arc4random()];
    return configuration;
}

- (void) saveHarvesterConfiguration:(NRMAHarvesterConfiguration*)harvestConfiguration
{
}

- (void) transitionToConnected:(NRMAHarvesterConfiguration*)configuration
{
}

@end

@interface NRMAHarvesterConfigurationRaceTests : NRMAAgentTestBase
{
    NRMAConfigurationReplacingHarvester* harvester;
}
@end

@implementation NRMAHarvesterConfigurationRaceTests

- (void) setUp
{
    [super setUp];

    NRMAAgentConfiguration* agentConfiguration = [[NRMAAgentConfiguration alloc] initWithAppToken:[[NRMAAppToken alloc] initWithApplicationToken:kNRMARaceTestAppToken]
                                                                                  collectorAddress:@"staging-mobile-collector.newrelic.com"
                                                                                      crashAddress:nil];
    [NRMAHarvestController initialize:agentConfiguration];

    harvester = [[NRMAConfigurationReplacingHarvester alloc] init];
    [harvester setAgentConfiguration:agentConfiguration];
    [[NRMAHarvestController harvestController] setHarvester:harvester];
}

- (void) tearDown
{
    [NRMAHarvestController stop];
    harvester = nil;
    [super tearDown];
}

- (void) runOnEveryCore:(void (^)(void))reader whileRepeating:(void (^)(void))writer
{
    atomic_store(&sNRMARaceTestFinished, false);
    atomic_store(&sNRMARaceTestReads, 0);

    NSUInteger readerCount = MAX([[NSProcessInfo processInfo] activeProcessorCount], (NSUInteger)4);
    dispatch_group_t readers = dispatch_group_create();
    for (NSUInteger i = 0; i < readerCount; i++) {
        dispatch_group_async(readers, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            unsigned long reads = 0;
            while (!atomic_load(&sNRMARaceTestFinished)) {
                @autoreleasepool {
                    reader();
                }
                reads++;
            }
            atomic_fetch_add(&sNRMARaceTestReads, reads);
        });
    }

    NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:kNRMARaceTestDuration];
    unsigned long writes = 0;
    while ([deadline timeIntervalSinceNow] > 0) {
        @autoreleasepool {
            writer();
        }
        writes++;
    }

    atomic_store(&sNRMARaceTestFinished, true);
    XCTAssertEqual(dispatch_group_wait(readers, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)), 0L,
                   @"reader threads did not finish");

    XCTAssertGreaterThan(writes, 0UL);
    XCTAssertGreaterThan(atomic_load(&sNRMARaceTestReads), 0UL);
}

- (void) assertCrossProcessIdentifierSurvivesRepeated:(void (^)(void))writer
{
    atomic_store(&sNRMARaceTestBadHeaders, 0);
    NSURLRequest* request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"https://example.com/"]];

    [self runOnEveryCore:^{
        NSMutableURLRequest* mutableRequest = [NRMAHTTPUtilities addCrossProcessIdentifier:request];
        NSString* header = [mutableRequest valueForHTTPHeaderField:NEW_RELIC_CROSS_PROCESS_ID_HEADER_KEY];
        if (header != nil && ![header hasPrefix:@"190#"]) {
            atomic_fetch_add(&sNRMARaceTestBadHeaders, 1);
        }
    } whileRepeating:writer];

    XCTAssertEqual(atomic_load(&sNRMARaceTestBadHeaders), 0UL);
}

- (void) testCrossProcessIdentifierWhileDisconnectedReplacesConfiguration
{
    NRMAConfigurationReplacingHarvester* writer = harvester;
    [self assertCrossProcessIdentifierSurvivesRepeated:^{
        [writer disconnected];
    }];
}

- (void) testCrossProcessIdentifierWhileStoredConfigurationIsCleared
{
    NRMAConfigurationReplacingHarvester* writer = harvester;
    [self assertCrossProcessIdentifierSurvivesRepeated:^{
        [writer disconnected];
        [writer clearStoredHarvesterConfiguration];
    }];
}

// +[NewRelicAgentInternal shutdown] calls it on the caller's thread, not the harvest thread.
- (void) testClearStoredHarvesterConfigurationWhileDisconnectedReplacesConfiguration
{
    NRMAConfigurationReplacingHarvester* writer = harvester;
    [self runOnEveryCore:^{
        [writer clearStoredHarvesterConfiguration];
    } whileRepeating:^{
        [writer disconnected];
    }];
}

@end

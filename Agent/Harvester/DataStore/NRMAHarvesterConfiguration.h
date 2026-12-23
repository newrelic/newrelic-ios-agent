//
//  NRHavesterConfiguration.h
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 8/27/13.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import <Foundation/Foundation.h>
#import "NRMADataToken.h"
#import "NRMATraceConfigurations.h"
#import "NRConstants.h"

#define kNRMA_LICENSE_KEY @"application_token"
#define kNRMA_COLLECT_NETWORK_ERRORS @"collect_network_errors"
#define kNRMA_CROSS_PROCESS_ID @"cross_process_id"
#define kNRMA_DATA_REPORT_PERIOD @"data_report_period"
#define kNRMA_DATA_TOKEN @"data_token"
#define kNRMA_ERROR_LIMIT @"error_limit"
#define kNRMA_REPORT_MAX_TRANSACTION_AGE @"report_max_transaction_age"
#define kNRMA_REPORT_MAX_TRANSACTION_COUNT @"report_max_transaction_count"
#define kNRMA_RESPONSE_BODY_LIMIT @"response_body_limit"
#define kNRMA_SERVER_TIMESTAMP @"server_timestamp"
#define kNRMA_STACK_TRACE_LIMIT @"stack_trace_limit"
#define kNRMA_AT_CAPTURE @"at_capture"
#define kNRMA_AT_MAX_SIZE @"activity_trace_max_size"
#define kNRMA_AT_MAX_SEND_ATTEMPTS @"activity_trace_max_send_attempts"
#define KNRMA_AT_MIN_UTILIZATION @"activity_trace_min_utilization"
#define kNRMA_ENCODING_KEY @"encoding_key"
#define kNRMA_ACCOUNT_ID @"account_id"
#define kNMRA_APPLICATION_ID @"application_id"
#define kNRMA_TRUSTED_ACCOUNT_KEY @"trusted_account_key"
#define kNRMA_ENTITY_GUID_KEY @"entity_guid"
#define kNRMA_CONFIG_KEY @"configuration"

// Session Replay Configuration Keys
#define kNRMA_SESSION_REPLAY_CONFIG_KEY @"session_replay"

#define kNRMA_SESSION_REPLAY_CONFIG_IDENTIFIER_KEY @"identifier"
#define kNRMA_SESSION_REPLAY_CONFIG_NAME_KEY @"name"
#define kNRMA_SESSION_REPLAY_CONFIG_OPERATOR_KEY @"operator"
#define kNRMA_SESSION_REPLAY_CONFIG_TYPE_KEY @"type"

#define kNRMA_SESSION_REPLAY_CONFIG_MASK_KEY @"mask"
#define kNRMA_SESSION_REPLAY_CONFIG_UNMASK_KEY @"unmask"
#define kNRMA_SESSION_REPLAY_CONFIG_TAG_KEY @"tag"
// The connect endpoint sends this for iOS apps; "tag" is what Android apps receive.
#define kNRMA_SESSION_REPLAY_CONFIG_ACCESSIBILITY_IDENTIFIER_KEY @"accessibilityIdentifier"
#define kNRMA_SESSION_REPLAY_CONFIG_CLASS_KEY @"class"

#define kNRMA_SESSION_REPLAY_CONFIG_ENABLED_KEY @"enabled"
#define kNRMA_SESSION_REPLAY_CONFIG_SAMPLERATE_KEY @"sampling_rate"
#define kNRMA_SESSION_REPLAY_CONFIG_ERRORRATE_KEY @"error_sampling_rate"
#define kNRMA_SESSION_REPLAY_CONFIG_AUTO_START_KEY @"auto_start"
#define kNRMA_SESSION_REPLAY_CONFIG_MODE_KEY @"mode"
#define kNRMA_SESSION_REPLAY_CONFIG_maskApplicationText_KEY @"mask_application_text"
#define kNRMA_SESSION_REPLAY_CONFIG_maskUserInputText_KEY @"mask_user_input_text"
#define kNRMA_SESSION_REPLAY_CONFIG_maskAllUserTouches_KEY @"mask_all_user_touches"
#define kNRMA_SESSION_REPLAY_CONFIG_maskAllImages_KEY @"mask_all_images"
#define kNRMA_SESSION_REPLAY_CONFIG_customMaskingRules_KEY @"custom_masking_rules"

// End Session Replay Configuration Keys

#define kNRMA_LOG_REPORTING_KEY @"logs"
#define kNRMA_LOG_REPORTING_SAMPLE_RATE_KEY @"sampling_rate"
#define KNRMA_REQUEST_HEADER_MAP_KEY @"request_headers_map"
#define kNRMA_LOG_REPORTING_ENABLED_KEY @"enabled"
#define kNRMA_LOG_REPORTING_LEVEL_KEY @"level"
#define kNRMA_LOG_REPORTING_LEVEL_DEFAULT @"WARN"

#define NRMA_DEFAULT_COLLECT_NETWORK_ERRORS YES  // boolean
#define NRMA_DEFAULT_REPORT_PERIOD 60            // seconds
#define NRMA_DEFAULT_ERROR_LIMIT 50              // errors
#define NRMA_DEFAULT_RESPONSE_BODY_LIMIT 2048    // bytes
#define NRMA_DEFAULT_STACK_TRACE_LIMIT 100       // stack frames
#define NRMA_DEFAULT_MAX_TRANSACTION_AGE 600     // seconds
#define NRMA_DEFAULT_MAX_TRANSACTION_COUNT 1000  // transactions
#define NRMA_DEFAULT_ACTIVITY_TRACE_MAX_SIZE 65535 // bytes
#define NRMA_DEFAULT_ACTIVITY_TRACE_MAX_SEND_ATTEMPTS 2 // max times to attempt to send a given AT
#define NRMA_DEFAULT_ACTIVITY_TRACE_MIN_UTILIZATION .3  // the minimum utilization of a trace, below this cut off are not reported
@interface NRMAHarvesterConfiguration : NSObject
@property(nonatomic,strong) NSString* application_token;
@property(nonatomic,assign) BOOL      collect_network_errors;
@property(atomic,strong) NSString* cross_process_id;
@property(nonatomic,assign) int       data_report_period;
@property(nonatomic,strong) NRMADataToken*  data_token;
@property(nonatomic,assign) int       error_limit;
@property(nonatomic,assign) int       report_max_transaction_age;
@property(nonatomic,assign) int       report_max_transaction_count;
@property(nonatomic,assign) int       response_body_limit;
@property(nonatomic,assign) long long server_timestamp;
@property(nonatomic,assign) int       stack_trace_limit;
@property(nonatomic,assign) int       activity_trace_max_size;
@property(nonatomic,assign) int       activity_trace_max_send_attempts;
@property(nonatomic,strong) NRMATraceConfigurations*  at_capture;
@property(nonatomic,assign) double    activity_trace_min_utilization;
@property(nonatomic,copy) NSString* encoding_key;
@property(nonatomic,assign) long long account_id;
@property(nonatomic,assign) long long application_id;
@property(nonatomic,strong) NSString* trusted_account_key;
@property(nonatomic,strong) NSString* entity_guid;
@property(nonatomic,assign) BOOL      log_reporting_enabled;
@property(nonatomic,assign) double    sampling_rate;
@property(nonatomic,assign) BOOL      has_log_reporting_config;
@property(nonatomic,copy) NSDictionary* request_header_map;


// CAN BE
// NONE < ERROR < WARN < INFO < DEBUG < AUDIT < VERBOSE
@property(nonatomic,copy) NSString* log_reporting_level;

// Session Replay Configuration

@property(nonatomic,assign) BOOL      has_session_replay_config;
@property(nonatomic,assign) BOOL      session_replay_enabled;
@property(nonatomic,assign) double    session_replay_sampling_rate;
@property(nonatomic,assign) double    session_replay_error_sampling_rate;
// NO: Session Replay doesn't start on its own, whatever the sampling rates say, and records
// only after the app calls recordReplay(). Defaults to YES.
@property(nonatomic,assign) BOOL      session_replay_auto_start;
// MASKING MODE
@property(nonatomic,copy) SessionReplayMaskingMode session_replay_mode;

@property(nonatomic,assign) BOOL      session_replay_maskApplicationText;
@property(nonatomic,assign) BOOL      session_replay_maskUserInputText;
@property(nonatomic,assign) BOOL      session_replay_maskAllUserTouches;
@property(nonatomic,assign) BOOL     session_replay_maskAllImages;


// Lists for tracking masked elements in SessionReplay
@property (nonatomic, strong) NSMutableArray *session_replay_maskedAccessibilityIdentifiers;
@property (nonatomic, strong) NSMutableArray *session_replay_maskedClassNames;


// Lists for tracking unmasked elements in SessionReplay
@property (nonatomic, strong) NSMutableArray *session_replay_unmaskedAccessibilityIdentifiers;
@property (nonatomic, strong) NSMutableArray *session_replay_unmaskedClassNames;

@property (nonatomic, strong) NSMutableArray *session_replay_customRules;

// End Session Replay Configuration

+ (id) defaultHarvesterConfiguration;
- (BOOL) isValid;
- (BOOL) isEqual:(id)object;
- (NSUInteger) hash;
- (id) initWithDictionary:(NSDictionary*)dict;
- (NSDictionary*) asDictionary;

- (void)addMaskedAccessibilityIdentifiers:(NSArray *)array;
- (void)removeMaskedAccessibilityIdentifier:(NSString *)identifier;
- (void)addMaskedClassNames:(NSArray *)array;
- (void)removeMaskedClassName:(NSString *)className;
- (void)addUnmaskedAccessibilityIdentifiers:(NSArray *)array;
- (void)removeUnmaskedAccessibilityIdentifier:(NSString *)identifier;
- (void)addUnmaskedClassNames:(NSArray *)array;
- (void)removeUnmaskedClassName:(NSString *)className;

@end


@interface SessionReplayCustomMaskingRule : NSObject
@property(nonatomic,copy) NSString*    identifier;
@property(nonatomic,copy) NSArray*     name;
@property(nonatomic,copy) NSString*    operatorName;
@property(nonatomic,copy) NSString*    type;
- (id) initWithDictionary:(NSDictionary*)dict;


@end


 //
//  NRMAHandledExceptions.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 6/26/17.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAHandledExceptions.h"

#include <Hex/HexController.hpp>
#include <Hex/HexPersistenceManager.hpp>
#import "NewRelicInternalUtils.h"
#import "NRMAExceptionReportAdaptor.h"
#import "NRLogger.h"
#import "NRMAJSON.h"
#import "HexUploadPublisher.hpp"
#import "NRMAHarvestController.h"
#import "NRMAAppToken.h"
#include <execinfo.h>
#include <exception>
#import "NRMAFlags.h"
#include <Analytics/AnalyticsController.hpp>
#import "NRMABool.h"
#import "NRMASupportMetricHelper.h"
#import "Constants.h"
#import "NRMAAttributeValidator.h"
#import <NewRelic/NewRelic-Swift.h>

// Session Replay Error Sampling
// END

@interface NRMAAnalytics(Protected)
// Because the NRMAAnalytics class interfaces with non Objective-C++ files, we cannot expose the API on the header. Therefore, we must use this reference. 
- (std::shared_ptr<NewRelic::AnalyticsController>&) analyticsController;
@end

const NSString* kHexBackupStoreFolder = @"hexbkup/";

// The unguarded bodies of the three public record* entry points. Every public
// entry point wraps its counterpart here in the crash boundary below; nothing
// else should call these directly.
@interface NRMAHandledExceptions (CrashBoundary)
- (void) nrma_recordErrorUnguarded:(NSError* _Nonnull)error
                        attributes:(NSDictionary* _Nullable)attributes
                         callstack:(void* _Nonnull * _Nonnull)callstack
                            length:(int)length;
- (void) nrma_recordHandledExceptionUnguarded:(NSException*)exception
                                   attributes:(NSDictionary*)attributes;
- (void) nrma_recordHandledExceptionWithStackTraceUnguarded:(NSDictionary*)exceptionDictionary;
@end

@implementation NRMAHandledExceptions {
    NewRelic::Hex::HexController* _controller;
    std::shared_ptr<NewRelic::AnalyticsController> _analytics;
    std::shared_ptr<NewRelic::Hex::HexPersistenceManager> _persistenceManager;
    std::shared_ptr<NewRelic::Hex::HexStore> _store;
    NewRelic::Hex::Report::ApplicationLicense* _appLicense;
    NewRelic::Hex::HexUploadPublisher* _publisher;

    NRMAAnalytics *analyticsParent;
    id<AttributeValidatorProtocol> _attributeValidator;

    // Single-flight guard for processAndPublishPersistedReports. Without it,
    // every harvest tick that sees the network reachable can spawn a fresh
    // backlog flush even while the previous one is still draining — under
    // low-bandwidth that races and creates duplicate uploads + FD pressure.
    BOOL _persistFlushInFlight;
}

- (void) dealloc {

    delete _controller;
    delete _appLicense;
    delete _publisher;

    self.sessionId = nil;
    self.sessionStartDate = nil;
    [_attributeValidator release];

    [super dealloc];
}

- (instancetype) initWithAnalyticsController:(NRMAAnalytics*)analytics
                            sessionStartTime:(NSDate*)sessionStartDate
                          agentConfiguration:(NRMAAgentConfiguration*)agentConfiguration
                                    platform:(NSString*)platform
                                   sessionId:(NSString*)sessionId
                                attributeValidator:(id<AttributeValidatorProtocol>) attributeValidator {
    if (analytics == nil || sessionStartDate == nil || [agentConfiguration applicationToken] == nil || platform == nil || sessionId == nil) {
        NSMutableArray* missingParams = [[NSMutableArray new] autorelease];
        if ([agentConfiguration applicationToken] == nil) [missingParams addObject:@"appToken"];
        if (platform == nil) [missingParams addObject:@"platformName"];
        if (sessionId == nil) [missingParams addObject:@"sessionId"];
        if (analytics == nil) [missingParams addObject:@"AnalyticsController"];
        if (sessionStartDate == nil) [missingParams addObject:@"SessionStartDate"];
        NRLOG_AGENT_ERROR(@"Failed to create handled exception object. Key parameter(s) are nil: %@. This will prevent handle exception reporting.",  [missingParams componentsJoinedByString:@", "]);
        return nil;
    }
    self = [super init];
    if (self) {
        analyticsParent = analytics;
        
        _attributeValidator = [attributeValidator retain];

        _analytics = std::shared_ptr<NewRelic::AnalyticsController>([analytics analyticsController]);
        self.sessionStartDate = sessionStartDate;
        std::vector<std::shared_ptr<NewRelic::Hex::Report::Library>> libs;
        NSString* appToken = agentConfiguration.applicationToken.value;
        NSString* protocol = agentConfiguration.useSSL?@"https://":@"http://";
        NSString* collectorHost = [NSString stringWithFormat:@"%@%@%@",
                                                             protocol,
                                                             agentConfiguration.collectorHost,
                                                             kNRMA_Collector_hex_url];

        NSString* version = [NRMAAgentConfiguration connectionInformation].applicationInformation.appVersion;

        if (appToken == nil || appToken.length == 0) {
            NRLOG_AGENT_ERROR(@"Failed to create Handled Exception Manager: missing application token.");
            return nil;
        }

        if (version == nil || version.length == 0) {
            NRLOG_AGENT_ERROR(@"Failed to create Handled Exception Manager: no version number.");
            return nil;
        }

        if (collectorHost == nil || collectorHost.length == 0) {
            NRLOG_AGENT_ERROR(@"Failed to create Handled Exception Manager: no host specified.");
            return nil;
        }

        if (sessionId == nil || sessionId.length == 0) {
            NRLOG_AGENT_ERROR(@"Failed to create Handled Exception Manager: session id not specified.");
            return nil;
        }

        self.sessionId = sessionId;

        _appLicense = new NewRelic::Hex::Report::ApplicationLicense(appToken.UTF8String);


        _publisher = new NewRelic::Hex::HexUploadPublisher([NewRelicInternalUtils getStorePath].UTF8String,
                                                                        appToken.UTF8String,
                                                                        version.UTF8String,
                                                                        collectorHost.UTF8String);

        NSString* backupStorePath = [NSString stringWithFormat:@"%@/%@",[NewRelicInternalUtils getStorePath],kHexBackupStoreFolder];
        NSError* error = nil;

        [[NSFileManager defaultManager] createDirectoryAtPath:backupStorePath
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&error];
        if (error) {
            NRLOG_AGENT_ERROR(@"NEWRELIC SETUP - Failed to create handled exceptions directory: %@",error);
        }

        _store = std::make_shared<NewRelic::Hex::HexStore>(backupStorePath.UTF8String);

        _persistenceManager = std::make_shared<NewRelic::Hex::HexPersistenceManager>(_store,_publisher);

        _controller = new NewRelic::Hex::HexController(std::shared_ptr<const NewRelic::AnalyticsController>(_analytics), std::make_shared<NewRelic::Hex::Report::AppInfo>(_appLicense, [self fbsPlatformFromString:platform], version.UTF8String), _publisher, _store, sessionId.UTF8String);
    }
    return self;
}

- (void) onHarvest {
    // Always upload handled exceptions from the on-disk store. Reports are persisted
    // by HexController::submit on the record path, and the persisted-report flush
    // deletes each report only once its upload is confirmed (see
    // HexStore::markUploaded). This keeps unconfirmed reports on disk across
    // launches / termination, and does not depend on the offline-storage flag —
    // a report is never destroyed before we know it was uploaded.
    NRMAReachability* r = [NewRelicInternalUtils reachability];
    @synchronized(r) {
#if TARGET_OS_WATCH
        NRMANetworkStatus status = [NewRelicInternalUtils currentReachabilityStatusTo:[NSURL URLWithString:[NewRelicInternalUtils collectorHostHexURL]]];
#else
        NRMANetworkStatus status = [r currentReachabilityStatus];
#endif
        if (status != NotReachable) {
            [self processAndPublishPersistedReports];
            // The in-memory keyContext is only a transient mirror of what submit()
            // already persisted to disk; reset it so reports are uploaded from disk
            // (the source of truth) without double-sending.
            _controller->resetKeyContext();
            _publisher->retry();
        }
    }
}

- (fbs::Platform) fbsPlatformFromString:(NSString*)platform {
    if ([platform isEqualToString:NRMA_OSNAME_TVOS]) {
        return fbs::Platform_tvOS;
    }
    else if ([platform isEqualToString:NRMA_OSNAME_WATCHOS]) {
        return fbs::Platform_watchOS;
    }
    return fbs::Platform_iOS;
}

- (void) checkOffline:(std::shared_ptr<NewRelic::Hex::Report::HexReport>) report
{
    if([NRMAFlags shouldEnableOfflineStorage]) {
        NRMAReachability* r = [NewRelicInternalUtils reachability];
        @synchronized(r) {
#if TARGET_OS_WATCH
            NRMANetworkStatus status = [NewRelicInternalUtils currentReachabilityStatusTo:[NSURL URLWithString:[NewRelicInternalUtils collectorHostHexURL]]];
#else
            NRMANetworkStatus status = [r currentReachabilityStatus];
#endif
            if (status == NotReachable) {
                report->setAttributeNoValidation(__kNRMA_Attrib_offline, true);
            }
        }
    }
}

// MARK: - Crash boundary
//
// Everything under the record* entry points is C++ that allocates: createReport(),
// the attribute maps, and the flatbuffer serialization inside HexStore::store().
// When the device is low on memory any of those allocations can throw
// std::bad_alloc, and a malformed report makes HexReport::finalize() throw
// std::invalid_argument. None of it used to be caught, so the throw unwound
// straight out through this Objective-C frame with no handler above it —
// std::terminate -> __cxa_call_terminate -> the host app is killed.
//
// Instrumentation must never be able to kill the app it is watching. Guarding
// here rather than inside HexController::submit() is deliberate: the throw can
// originate in createReport() and in the attribute plumbing, both of which run
// before submit() is reached. On failure the report is dropped and we return.
//
// Only C++ exceptions are absorbed. Objective-C exceptions are re-thrown, because
// they mean API misuse rather than a resource failure — the canonical case is an
// NSError whose localizedDescription is not a string, where -UTF8String raises
// NSInvalidArgumentException. Swallowing that would hide a caller's bug, and
// TestHandledExceptionController asserts it still propagates. The explicit
// catch (id) is required: in Objective-C++ a bare catch (...) also catches @throw.
//
// See GitHub issue #884 / NR-614312.

- (void) recordError:(NSError * _Nonnull)error
          attributes:(NSDictionary* _Nullable)attributes
{
    // Capture the backtrace in the public entry point, not in the unguarded
    // body. -createThreadVector:length: discards a fixed number of leading
    // agent frames (kNRMARecordErrorAgentFrames), so the capture point has to
    // sit at a fixed depth below the customer's call site.
    void* callstack[1024];
    int frames = backtrace(callstack, 1024);

    try {
        [self nrma_recordErrorUnguarded:error
                             attributes:attributes
                              callstack:callstack
                                 length:frames];
    } catch (id objcException) {
        @throw objcException;   // API misuse — not ours to swallow
    } catch (const std::exception& e) {
        NRLOG_AGENT_ERROR(@"Dropped handled error report for domain \"%@\": %s", error.domain, e.what());
    } catch (...) {
        NRLOG_AGENT_ERROR(@"Dropped handled error report for domain \"%@\": unknown C++ exception", error.domain);
    }
}

- (void) recordHandledException:(NSException*)exception
                     attributes:(NSDictionary*)attributes
{
    try {
        [self nrma_recordHandledExceptionUnguarded:exception attributes:attributes];
    } catch (id objcException) {
        @throw objcException;   // API misuse — not ours to swallow
    } catch (const std::exception& e) {
        NRLOG_AGENT_ERROR(@"Dropped handled exception report \"%@\": %s", exception.name, e.what());
    } catch (...) {
        NRLOG_AGENT_ERROR(@"Dropped handled exception report \"%@\": unknown C++ exception", exception.name);
    }
}

- (void) recordHandledExceptionWithStackTrace:(NSDictionary*)exceptionDictionary
{
    try {
        [self nrma_recordHandledExceptionWithStackTraceUnguarded:exceptionDictionary];
    } catch (id objcException) {
        @throw objcException;   // API misuse — not ours to swallow
    } catch (const std::exception& e) {
        NRLOG_AGENT_ERROR(@"Dropped handled exception report with stack trace: %s", e.what());
    } catch (...) {
        NRLOG_AGENT_ERROR(@"Dropped handled exception report with stack trace: unknown C++ exception");
    }
}

- (void) nrma_recordErrorUnguarded:(NSError * _Nonnull)error
                        attributes:(NSDictionary* _Nullable)attributes
                         callstack:(void* _Nonnull * _Nonnull)callstack
                            length:(int)frames
{
    if([NRMAFlags shouldEnableNewEventSystem]){
        auto resultMap = [self getSessionAttributesResultMap];

        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                error.localizedDescription.UTF8String,
                                                error.domain.UTF8String,
                                                resultMap,
                                                [self createThreadVector:callstack length:frames]
                                                );
        
        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        // §5.5's referrer plumbing, so a handled error can be joined back to the screen it
        // happened on.
        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:attributes];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributesNewValidation:mergedAttributes];
        }

        report->setAttributeNoValidation("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);

        report->setAttributeNoValidation("isHandledError", true);
        [self checkOffline:report];

        _controller->submit(report);
    }
    else {
        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                error.localizedDescription.UTF8String,
                                                error.domain.UTF8String,
                                                [self createThreadVector:callstack length:frames]
                                                );

        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:attributes];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributes:mergedAttributes];
        }

        report->setAttribute("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);

        report->setAttribute("isHandledError", true);

        [self checkOffline:report];

        _controller->submit(report);
    }
}

- (void) nrma_recordHandledExceptionUnguarded:(NSException*)exception
                                   attributes:(NSDictionary*)attributes {
    if (exception == nil) {
        NRLOG_AGENT_ERROR(@"Ignoring nil exception.");
        return;
    }


    NSString* eName = exception.name;
    if(!eName) {
        eName = NSStringFromClass([exception class]);
    }

    if (!exception.callStackReturnAddresses.count) {
        NRLOG_AGENT_ERROR(@"Invalid exception. \"%@\" was recorded without being thrown. +[NewRelic %@] is reserved for thrown exceptions only.", eName, NSStringFromSelector(_cmd));
        return;
    }

    NSString* eReason = @"";
    if(exception.reason) {
        eReason = exception.reason;
    }
    if([NRMAFlags shouldEnableNewEventSystem]){
        auto resultMap = [self getSessionAttributesResultMap];
        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                eReason.UTF8String,
                                                eName.UTF8String,
                                                resultMap,
                                                [self createThreadVector:exception]
                                                );
        report->setAttributeNoValidation("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);
        
        [self checkOffline:report];

        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        // §5.5's referrer plumbing, so a handled exception can be joined back to the screen it
        // happened on.
        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:attributes];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributesNewValidation:mergedAttributes];
        }

        _controller->submit(report);
    }
    else {
        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                eReason.UTF8String,
                                                eName.UTF8String,
                                                [self createThreadVector:exception]);


        report->setAttribute("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);

        [self checkOffline:report];

        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:attributes];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributes:mergedAttributes];
        }

        _controller->submit(report);
    }
}

- (void) recordHandledException:(NSException*)exception {
    [self recordHandledException:exception
                      attributes:nil];
}

// Leading frames to discard from a backtrace() captured in
// -recordError:attributes:: [0] is -recordError:attributes: itself and [1] is
// the +[NewRelic recordError:...] class method above it. The customer's call
// site is frame [2]. Callers must capture the backtrace at exactly that depth.
static const int kNRMARecordErrorAgentFrames = 2;

- (std::vector<std::shared_ptr<NewRelic::Hex::Report::Thread>>) createThreadVector:(void**)stack length:(int)length {
    std::vector<std::shared_ptr<NewRelic::Hex::Report::Thread>> threadVector;
    std::vector<NewRelic::Hex::Report::Frame> frameVector;

    for(int i = kNRMARecordErrorAgentFrames; i < length; i++) {
        frameVector.push_back(NewRelic::Hex::Report::Frame(" ", (uint64_t)stack[i]));
    }
    threadVector.push_back(std::make_shared<NewRelic::Hex::Report::Thread>(frameVector));
    return threadVector;
}

- (std::vector<std::shared_ptr<NewRelic::Hex::Report::Thread>>) createThreadVector:(NSException*)exception {
    std::vector<std::shared_ptr<NewRelic::Hex::Report::Thread>> threadVector;
    std::vector<NewRelic::Hex::Report::Frame> frameVector;

    // We want to use callStackReturnAddresses rather than callStackSymbols It is a much less expensive call, and symbols will not be available On symbol-stripped binaries, anyway.
    for (NSNumber* frame in exception.callStackReturnAddresses) {
        frameVector.push_back(NewRelic::Hex::Report::Frame(" ", [frame unsignedLongLongValue]));
    }
    threadVector.push_back(std::make_shared<NewRelic::Hex::Report::Thread>(frameVector));
    return threadVector;
}

- (void) processAndPublishPersistedReports {
    @synchronized(self) {
        if (_persistFlushInFlight) return;
        _persistFlushInFlight = YES;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @try {
            _persistenceManager->retrieveAndPublishReports();
        }
        @catch (NSException* ex) {
            NRLOG_AGENT_ERROR(@"persisted-report flush threw: %@", ex);
        }
        @finally {
            @synchronized(self) {
                _persistFlushInFlight = NO;
            }
        }
    });
}

- (void) nrma_recordHandledExceptionWithStackTraceUnguarded:(NSDictionary*)exceptionDictionary {

    NSString* eName = exceptionDictionary[@"name"];
    NSString* eReason = exceptionDictionary[@"reason"];
    NSMutableArray* stackTraceElements = exceptionDictionary[@"stackTraceElements"];

    // Begin: Assemble threadVector from the stackTraceElements dict.
    std::vector<std::shared_ptr<NewRelic::Hex::Report::Thread>> threadVector;
    std::vector<NewRelic::Hex::Report::Frame> frameVector;

    for (NSDictionary* frameDict in stackTraceElements) {
        NSString* className = frameDict[@"class"];
        if (!className) className = @" ";
        NSString* methodName = frameDict[@"method"];
        if (!methodName) methodName = @" ";
        NSString* fileName = frameDict[@"file"];
        if (!fileName) fileName = @" ";

        NSString* lineNumber = frameDict[@"line"];
        if (!lineNumber) lineNumber = @"1";
        frameVector.push_back(NewRelic::Hex::Report::Frame(className.UTF8String, methodName.UTF8String, fileName.UTF8String, (int64_t) [lineNumber intValue]));
    }

    threadVector.push_back(std::make_shared<NewRelic::Hex::Report::Thread>(frameVector));
    // END: Assemble threadVector from the stackTraceElements dict.

    if([NRMAFlags shouldEnableNewEventSystem]){
        auto resultMap = [self getSessionAttributesResultMap];
        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                eReason.UTF8String,
                                                eName.UTF8String,
                                                resultMap,
                                                threadVector);
        report->setAttributeNoValidation("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);
        [self checkOffline:report];

        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        // §5.5's referrer plumbing, so a handled exception can be joined back to the screen it
        // happened on.
        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:exceptionDictionary];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributesNewValidation:mergedAttributes];
        }

        _controller->submit(report);
    }
    else {
        auto report = _controller->createReport(uint64_t([[[NSDate new] autorelease] timeIntervalSince1970] * 1000),
                                                eReason.UTF8String,
                                                eName.UTF8String,
                                                threadVector);

        report->setAttribute("timeSinceLoad", [[[NSDate new] autorelease] timeIntervalSinceDate:self.sessionStartDate]);
        [self checkOffline:report];

        NRMAExceptionReportAdaptor* contextAdapter = [[[NRMAExceptionReportAdaptor alloc] initWithReport:report attributeValidator:_attributeValidator] autorelease];

        NSDictionary *mergedAttributes = [NRMAMobileViews mergeReferrerAttributesInto:exceptionDictionary];
        if (mergedAttributes != nil) {
            [contextAdapter addAttributes:mergedAttributes];
        }

        _controller->submit(report);
    }
}

- (std::map<std::string, std::shared_ptr<NewRelic::AttributeBase> >) getSessionAttributesResultMap {

    // Convert NSDictionary => std::map<std::string, std::shared_ptr<NewRelic::AttributeBase> >
    std::map<std::string, std::shared_ptr<NewRelic::AttributeBase> > resultMap;

    NSString *sessionAttributes = [analyticsParent sessionAttributeJSONString];
    if (sessionAttributes == nil || [sessionAttributes length] == 0) {
        return resultMap;
    }
    NSDictionary* dictionary = [NRMAJSON JSONObjectWithData:[sessionAttributes dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0
                                                        error:nil];

    for (NSString *key in dictionary) {
        id value = [dictionary objectForKey:key];

        if ([value isKindOfClass:[NSNumber class]]) {
            NSNumber* number = (NSNumber*)value;
            if ([NewRelicInternalUtils isFloat:number]) {

                auto baseValue = NewRelic::Value::createValue([number floatValue]);

                auto attribute = std::make_shared<NewRelic::AttributeBase>(NewRelic::AttributeBase([key UTF8String],baseValue));

                resultMap.insert(std::make_pair([key UTF8String], attribute));
            }
            else if ([NewRelicInternalUtils isInteger:number]) {

                auto baseValue = NewRelic::Value::createValue([number longLongValue]);

                auto attribute = std::make_shared<NewRelic::AttributeBase>(NewRelic::AttributeBase([key UTF8String],baseValue));

                resultMap.insert(std::make_pair([key UTF8String], attribute));
            }
            else if ([NewRelicInternalUtils isBool:number]) {
                auto baseValue = NewRelic::Value::createValue([number boolValue]);

                auto attribute = std::make_shared<NewRelic::AttributeBase>(NewRelic::AttributeBase([key UTF8String],baseValue));

                resultMap.insert(std::make_pair([key UTF8String], attribute));
            }
        } else if ([value isKindOfClass:[NSString class]]) {
            auto baseValue = NewRelic::Value::createValue([value UTF8String]);

            auto attribute = std::make_shared<NewRelic::AttributeBase>(NewRelic::AttributeBase([key UTF8String],baseValue));

            resultMap.insert(std::make_pair([key UTF8String], attribute));
        } else if([value isKindOfClass:[NRMABool class]]) {
            long long longValue = ((NRMABool*)value).value;
            auto baseValue = NewRelic::Value::createValue(longValue);

            auto attribute = std::make_shared<NewRelic::AttributeBase>(NewRelic::AttributeBase([key UTF8String],baseValue));

            resultMap.insert(std::make_pair([key UTF8String], attribute));
        } else {
            continue;
        }
    }

    return resultMap;
}

@end

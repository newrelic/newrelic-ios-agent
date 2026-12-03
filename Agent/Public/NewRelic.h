//
//  New Relic for Mobile -- iOS edition
//
//  See:
//    https://docs.newrelic.com/docs/mobile-monitoring for information
//    https://docs.newrelic.com/docs/release-notes/mobile-release-notes/xcframework-release-notes/ for release notes
//
//  Copyright © 2023 New Relic. All rights reserved.
//  See https://docs.newrelic.com/docs/licenses/ios-agent-licenses for license details
//


/*
 *  This document describes various APIs available to further customize New Relic's
 *  data collection.
 */

#import <NewRelic/NewRelicFeatureFlags.h>
#import <NewRelic/NRConstants.h>
#import <NewRelic/NRTimer.h>
#import <NewRelic/NRLogger.h>
#import <NewRelic/NewRelicCustomInteractionInterface.h>
#import <NewRelic/NRGCDOverride.h>
#import <NewRelic/NRSessionFlowDiagramOptions.h>

#ifdef __cplusplus
extern "C" {
#endif



@interface NewRelic : NSObject

/**************************************/
/** Initializing the New Relic agent **/
/**************************************/


#pragma mark - Helpers for trying out New Relic features

/*!
 * Throws a demo run-time exception named "NewRelicDemoException" to test 
 * New Relic Crash Reporting. 
 *
 * @param message the message attached to the exception
 *
 */

+ (void) crashNow:(NSString* __nullable)message;

/*!
 * Throws a demo run-time exception named "NewRelicDemoException" to test 
 * New Relic Crash Reporting. 
 *
 *
 */

+ (void) crashNow;

#pragma mark - Logging

+ (void) logInfo:(NSString* __nonnull) message;
+ (void) logError:(NSString* __nonnull) message;
+ (void) logVerbose:(NSString* __nonnull) message;
+ (void) logWarning:(NSString* __nonnull) message;
+ (void) logAudit:(NSString* __nonnull) message;
+ (void) logDebug:(NSString* __nonnull) message;
// Only one level can be passed, no passing bitsets (multiple log levels at once.)
+ (void) log:(NSString* __nonnull) message level:(NRLogLevels)level;
// Dict should contain at minimum => String: "message" and String: "logLevel" where logLevel is one of NONE < ERROR < WARN < INFO < DEBUG < VERBOSE
+ (void) logAll:(NSDictionary* __nonnull) dict;

+ (void) logAttributes:(NSDictionary* __nonnull) dict;

+ (void) logErrorObject:(NSError* __nonnull) error;

#pragma mark - Configuring the New Relic SDK

/*!
 Set this bit-wise flag to enable/disable  features.

 @param featureFlags the NR_OPTIONS bitwise-flag
 
 Note these flags must be set before calling -startWithApplicationToken:
      See NewRelicFeatureFlags.h for more flag details.

*/
+ (void) enableFeatures:(NRMAFeatureFlags)featureFlags;
+ (void) disableFeatures:(NRMAFeatureFlags)featureFlags;


/*! 

 @param enabled enable or disable crash reporting

 @note call this method before +startWithApplicationToken.
       it will only be effective called before this method.

*/
+ (void) enableCrashReporting:(BOOL)enabled;

/*!
 Sets the version of the application reported to New Relic.

 Normally New Relic will use the CFBundleShortVersionString when reporting application version.
 Override the reported version by calling this method *before* calling startWithApplicationToken:.

 @param versionString The string to display as this application's version
 */
+ (void)setApplicationVersion:(NSString *_Nonnull)versionString;


/*!
 Sets the build number of the application reported in crashes to New Relic.
 
 Normally New Relic will use the CFBundleVersion when reporting the build number.
 Override the reported version by calling this method *before* calling startWithApplicationToken:.
 */

+ (void) setApplicationBuild:(NSString *_Nonnull)buildNumber;

/*!
 *  set the application platform with which the app was built.
 *  Default is 'Native'.
 *  Some supported platforms may automatically be detected.
 */

+ (void) setPlatform:(NRMAApplicationPlatform)platform;

/*!
 Returns the current anonymous Session Identifier string reported to New Relic.
 The SessionId changes each time your app comes to the foreground on the device.
 This value will be present in all events recorded in New Relic Insights.
 */
+ (NSString* _Null_unspecified) currentSessionId;


/*!
 * Returns a string that can be added to uninstrumented network requests under 
 * the header name "X-NewRelic-ID" and it will allow New Relic to record 
 * cross application tracing.
 */
+ (NSString* _Nullable) crossProcessId;

/*!
 Stops New Relic data collection.

 Call this to stop reporting all data to New Relic for the rest of the apps lifetime.
 You must restart the application and call start to reenable New Relic.
 */
+ (void)shutdown;

/*!
 Starts New Relic data collection.

 Call this at the beginning of your UIApplicationDelegate's application:didFinishLaunchingWithOptions: method.
 You can find your App Token in the Settings tab of your mobile app See docs for more info.
 https://docs.newrelic.com/docs/mobile-monitoring/new-relic-mobile/maintenance/viewing-your-application-token//

 Note that each app within New Relic has a unique app token, be sure to use the correct one.
 */
+ (void)startWithApplicationToken:(NSString*_Nonnull)appToken;

+ (void)startWithApplicationToken:(NSString*_Nonnull)appToken
			  andCollectorAddress:(NSString*_Nonnull)url
		 andCrashCollectorAddress:(NSString*_Nonnull)crashCollectorUrl;

/*!

 This method is now deprecated. All agent connects will be using SSL despite the value of `disabledSSL` flag.

 use +(void) startWithApplicationToken: instead.

 */
+ (void)startWithApplicationToken:(NSString*_Nonnull)appToken withoutSecurity:(BOOL)disableSSL __attribute__ ((deprecated));


#pragma mark - Custom instrumentation

/*!
 Create and start a timer object.

 When using our API to track your own data:
 1) Call createAndStartTimer to retrieve a new, running timer object immediately before beginning whatever work you are tracking.
 2) Call [theTimer stopTimer] immediately after the work is complete.
 3) Pass your timer object into the NewRelic API when recording your data.

 Note that all public NewRelic notice... and record... API methods will stop the timer objects you pass in to them.
 */
+ (NRTimer * _Null_unspecified)createAndStartTimer;


/************************/
/** Interaction Traces **/
/************************/

/*******************************************************************************
 * + (NSString*) startInteractionWithName:(NSString*)interactionName;
 *
 * Parameters:
 *      NSString* interactionName:
 *          required parameter.
 *
 * Return Value:
 *      The return value is an interactionIdentifier that must be passed to stopCurrentInteraction:
 *      if stopCurrentInteraction: is called.
 *      it's not required to call stopCurrentInteraction: after calling start
 *      because startInteractionWithName: will eventually complete intelligently.
 * Discussion:
 *      This method will start an Interaction Trace.
 *      Using interactionName as the name
 *      The interaction will record all instrumented methods until a timeout
 *      occurs, or stopCurrentInteraction is called.
 *
 *      https://docs.newrelic.com/docs/mobile-monitoring/mobile-sdk-api/new-relic-mobile-sdk-api/working-ios-sdk-api#interactions
 *
 * Note:
 *     - NR_START_NAMED_INTERACTION(NSString* name) is a helper
 *       macro that will handle most cases.
 ******************************************************************************/
+ (NSString* _Null_unspecified) startInteractionWithName:(NSString* _Null_unspecified)interactionName;

#define NR_START_NAMED_INTERACTION(name) [NewRelic startInteractionWithName:name]
/*******************************************************************************
 *  + (void) stopCurrentInteraction(NSString*)InteractionIdentifier;
 *
 *  Parameters:
 *      NSString* InteractionIdentifier:
 *          the value returned by startInteractionWithName:
 *          It is required to pass this string to manually complete the Interaction Trace.
 *  Discussion:
 *      this method will stop the Interaction trace associated with the interactionIdentifier (returned
 *      by the startInteractionWithName: method). It's not necessary to call this method to
 *      complete an interaction trace (an interaction trace will intelligently complete on its own).
 *      However, use this method if you want a more discrete interaction period.
 *  
 *  Note:
 *      NR_INTERACTION_STOP(NSString* interactionIdentifier) is a helper macro for stopCurrentInteraction.
 *
 ******************************************************************************/
+ (void) stopCurrentInteraction:(NSString* _Null_unspecified)interactionIdentifier;
#define NR_INTERACTION_STOP(interactionIdentifier) [NewRelic stopCurrentInteraction:interactionIdentifier]

/************************/
/**   Method Tracing   **/
/************************/



/*******************************************************************************
 *
 *  + (void) startTracingMethod:(SEL)selector
 *                        object:(id)object
 *                         timer:(NRTimer*)timer
 *
 *  Parameters: 
 *      SEL selector:
 *          should be the selector of the surrounding method
 *          used to name the Trace element
 *      id object:
 *          should be the "self" reference of the surrounding method
 *      NRTimer* timer:
 *          should be an NRTimer initialized just prior to calling this method
 *          and later passed to +endTracingMethodWithTimer:
 *
 *  Discussion:
 *      This method adds a new method trace to the currently running 
 *      Interaction Trace. If no interaction trace is running, nothing will
 *      happen. This method should be called at the beginning of
 *      the method you wish to instrument. The timer parameter is a New Relic 
 *      defined object that only needs to be created just prior to calling this
 *      method and must stay in memory until it is passed to the
 *      +endTracingMethodWithTimer: method call at the end of the custom 
 *      instrumented method.
 *
 *      Note:
 *          - NR_TRACE_METHOD_START is a helper macro that handles the
 *            creation of the NRTimer and the +startTraceMethod:... method call
 *            Please observer that this should be called in tandem with 
 *            NR_ARC_TRACE_METHOD_STOP or NR_NONARC_TRACE_METHOD_STOP
 *            see +endTracingMethodWithTimer: for more details.

 ******************************************************************************/

+ (void) startTracingMethod:(SEL _Null_unspecified)selector
                     object:(id _Null_unspecified)object
                      timer:(NRTimer* _Null_unspecified)timer
                   category:(enum NRTraceType)category;

#define NR_TRACE_METHOD_START(traceCategory)  NRTimer *__nr__trace__timer = [[NRTimer alloc] init]; [NewRelic startTracingMethod:_cmd object:self timer:__nr__trace__timer category:traceCategory];



/*******************************************************************************
 *
 *  + (void) endTracingMethodWithTimer:(NRTimer*)timer
 *
 *  Parameters:
 *      NRTimer* timer:
 *          this should be the timer that was passed to 
 *          +startTracingMethod:object:timer: at the beginning of the method
 *          you wish to instrument.
 *
 *  Discussion:
 *      This method should be called at the end of any method you instrument
 *      with +startTracingMethod:object:timer:. Failure to do some will result
 *      in an unhealthy timeout of the running Interaction Trace. If no 
 *      Interaction Trace is running, this method will do nothing.
 *  
 *  Note: 
 *      - NR_ARC_TRACE_METHOD_STOP and NR_NONARC_TRACE_METHOD_STOP are helper
 *        macros designed to be used in tandem with NR_TRACE_METHOD_START.
 *        the only difference between the two is NR_NONARC_TRACE_METHOD_STOP
 *        cleans up the NRTimer created with NR_TRACE_METHOD_START;
 *
 ******************************************************************************/

+ (void) endTracingMethodWithTimer:(NRTimer* _Null_unspecified)timer;

#define NR_TRACE_METHOD_STOP   [NewRelic endTracingMethodWithTimer:__nr__trace__timer]; __nr__trace__timer = nil;
#define NR_NONARC_TRACE_METHOD_STOP   [NewRelic endTracingMethodWithTimer:__nr__trace__timer]; [__nr__trace__timer release];__nr__trace__timer = nil;








#pragma mark - Recording custom metrics

/************************/
/**      Metrics       **/
/************************/

// Metrics hold the format "/Custom/${category}/${name}/[${valueUnit}|${countUnit}]"
// category             : a descriptive identifier to categorize the metric
// name                 : a recognizable name
// valueUnit (optional) : the units describing the value added to the metric
//                        (e.g.: seconds, percent) countUnit (optional) : the unit
//                        of the metric itself (e.g.:  calls, operations, views)
//  e.g.: /Custom/ViewLoadingPerformance/MyView[seconds|load]
//      this metric would represent the the load time of MyView in seconds.
//      The unit of the value passed is seconds, and each metric recorded
//      represents a view 'load'.
//
//      /Custom/Usage/PageViews[|count]
//      this metric represents page views. It has no value unit, but each metric
//      represents a count.
//
//      /Custom/Performance/DBWrites[bytes/second]
//      this one doesn't have a count unit but the value units are bytes/second
//
//  Some common units are provided in NRConstants.h
//
//  metrics are all accumulated and stored with: total, min, max, count, and
//  sum of squares.
//
// More details @ http://docs.newrelic.com/docs/plugin-dev/metric-units-reference




/*******************************************************************************
 *
 *  + (void)recordMetricsWithName:(NSString*)name
 *                       category:(NSString*)category;
 *
 *  Parameters:
 *      NSString* name: 
 *          The metrics name.
 *      NSString* category:
 *          A descriptive category.
 *
 *  Discussion:
 *      This method will record a metric without units and a value of 1
 *
 *  Note:
 *      Avoid Using variable string in names and categories, such as GUIDs, to 
 *      avoid metric grouping issues.
 *      More details @ http://docs.newrelic.com/docs/features/metric-grouping-issues
 *
 *
 ******************************************************************************/

+ (void) recordMetricWithName:(NSString * _Nonnull)name
                     category:(NSString * _Nonnull)category;

/*******************************************************************************
 *
 *  + (void)recordMetricsWithName:(NSString*)name
 *                       category:(NSString*)category
 *                          value:(NSNumber*)value;
 *
 *  Parameters:
 *      NSString* name:
 *          The metrics name.
 *      NSString* category:
 *          A descriptive category.
 *      NSNumber* value:
 *          The value you wish to record. This value will be handled as a double
 *
 *  Discussion:
 *      This method will record a metric without units
 *  Note:
 *      Avoid Using variable string in names and categories, such as GUIDs, to
 *      avoid metric grouping issues.
 *       More details @ http://docs.newrelic.com/docs/features/metric-grouping-issues
 *
 *
 ******************************************************************************/


+ (void) recordMetricWithName:(NSString * _Nonnull)name
                     category:(NSString * _Nonnull)category
                        value:(NSNumber * _Nonnull)value;

// adds a unit for the value
/*
 * while there are a few predefined units please feel free to add your own by
 * typecasting an NSString.
 *
 * The unit names may be mixed case and may consist strictly of alphabetical
 * characters as well as the _, % and / symbols. Case is preserved.
 * Recommendation: Use uncapitalized words, spelled out in full.
 * For example, use second not Sec.
 */

/*******************************************************************************
 *
 *  + (void)recordMetricsWithName:(NSString*)name
 *                       category:(NSString*)category
 *                          value:(NSNumber*)value
 *                     valueUnits:(NRMetricUnit*)valueUnits;
 *
 *  Parameters:
 *      NSString* name:
 *          The metrics name.
 *      NSString* category:
 *          A descriptive category.
 *      NSNumber* value:
 *          The value you wish to record. This value will be handled as a double
 *      NRMetricUnit* valueUnits:
 *          Represents the units of value.
 *
 *  Discussion:
 *      This method adds on the last with the addition of setting the value
 *      Units. 
 *
 *      NRMetricUnit is a redefinition of NSString.  The unit names may be mixed
 *      case and must consist strictly of alphabetical characters as well as
 *      the _, % and / symbols. Case is preserved. Recommendation: Use 
 *      uncapitalized words, spelled out in full. For example, use second not
 *      Sec. While there are a few predefined units please feel free to add
 *       your own by typecasting an NSString.
 *
 *  Note:
 *      Avoid Using variable string in names and categories, such as GUIDs, to
 *      avoid metric grouping issues.
 *       More details @ http://docs.newrelic.com/docs/features/metric-grouping-issues
 *
 *
 ******************************************************************************/


+ (void) recordMetricWithName:(NSString * _Nonnull)name
                     category:(NSString * _Nonnull)category
                        value:(NSNumber * _Nonnull)value
                   valueUnits:(NRMetricUnit* _Nullable)valueUnits;

// adds count units default is just "sample"
// The count is the number of times the particular metric is recorded
// so the countUnits could be considered the units of the metric itself.

/*******************************************************************************
 *
 *  + (void)recordMetricsWithName:(NSString*)name
 *                       category:(NSString*)category
 *                          value:(NSNumber*)value
 *                     valueUnits:(NRMetricUnit*)valueUnits
 *                     countUnits:(NRMetricUnit*)countUnits;
 *
 *  Parameters:
 *      NSString* name:
 *          The metrics name.
 *      NSString* category:
 *          A descriptive category.
 *      NSNumber* value:
 *          Must be greater than 0 or else nothing is recorded. The value you 
 *          wish to record. This value will be handled as a double.
 *      NRMetricUnit* valueUnits:
 *          Optional: Represents the units of value.
 *      NRMetricUnit* countUnits:
 *          Optional: represents the units of the metric.
 *
 *  Discussion:
 *      This method adds on the last with the addition of setting the optional
 *      parameter countUnits.
 *
 *      NRMetricUnit is a redefinition of NSString.  The unit names may be mixed
 *      case and must consist strictly of alphabetical characters as well as
 *      the _, % and / symbols. Case is preserved. Recommendation: Use
 *      uncapitalized words, spelled out in full. For example, use second not
 *      Sec. While there are a few predefined units please feel free to add
 *       your own by typecasting an NSString.
 *
 *  Note:
 *      Avoid Using variable string in names and categories, such as GUIDs, to
 *      avoid metric grouping issues.
 *       More details @ http://docs.newrelic.com/docs/features/metric-grouping-issues
 *
 *
 ******************************************************************************/

+ (void) recordMetricWithName:(NSString * _Nonnull)name
                     category:(NSString * _Nonnull)category
                        value:(NSNumber * _Nonnull)value
                   valueUnits:(NRMetricUnit * _Nullable)valueUnits
                   countUnits:(NRMetricUnit * _Nullable)countUnits;



#pragma mark - Recording custom network events
+  (void)setURLRegexRules:(NSDictionary<NSString *, NSString *> *_Nonnull)regexRules;

/*********************************/
/**      Network Requests       **/
/*********************************/

/*******************************************************************************
 * Manually record any transactional, HTTP-like network request that completes.
 *  Parameters:
 *      NSURL* URL:
 *          The URL of the request.
 *      NRTimer* timer:
 *          A timer that captures the start and end of the request.
 *      NSDictionary* headers:
 *          A dictionary of the headers returned in the server response.
 *      NSInteger httpStatusCode:
 *          The status code of the HTTP response.
 *      NSUInteger bytesSent:
 *          The number of bytes sent in the request body.
 *      NSUInteger bytesReceived:
 *          The number of bytes received in the response body.
 *      NSData* responseData:
 *          The response body data returned by the server.
 *          Used when recording a traced server error.
 *      NSDictionary* params:
 *          Unused.
 *
 * New Relic will track the URL, response time, status code, and data send/received.
 * If the response headers dictionary contains a X-NewRelic-AppData header, New Relic
 * will track the association between the mobile app and the web server and
 * display the correlation and the server vs. network vs. queue time in the New Relic UI.
 *
 * If the HTTP status code indicates an error (400 and above) New Relic will also
 * track this request as a server error, optionally capturing the response type
 * and encoding from the headers dictionary and the response body data as a
 * server error in the New Relic UI.
 *******************************************************************************/

+ (void)noticeNetworkRequestForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                         withTimer:(NRTimer* _Null_unspecified)timer
                   responseHeaders:(NSDictionary* _Null_unspecified)headers
                        statusCode:(NSInteger)httpStatusCode
                         bytesSent:(NSUInteger)bytesSent
                     bytesReceived:(NSUInteger)bytesReceived
                      responseData:(NSData * _Null_unspecified)responseData
                      traceHeaders:(NSDictionary<NSString*,NSString*>* _Nullable)traceHeaders
                         andParams:(NSDictionary * _Nullable)params;

/*******************************************************************************
 * Manually record any transactional, HTTP-like network request that completes.
 *      double startTime:
 *          A double that captures the start time of the request.
 *      double endTime:
 *          A double that captures the end time of the request.
 *******************************************************************************/

+ (void)noticeNetworkRequestForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                        startTime:(double)startTime
                        endTime:(double)endTime
                   responseHeaders:(NSDictionary* _Null_unspecified)headers
                        statusCode:(NSInteger)httpStatusCode
                         bytesSent:(NSUInteger)bytesSent
                     bytesReceived:(NSUInteger)bytesReceived
                      responseData:(NSData * _Null_unspecified)responseData
                      traceHeaders:(NSDictionary* _Nullable)traceHeaders
                         andParams:(NSDictionary * _Nullable)params;

/*******************************************************************************
 * Manually record a failed transactional network request.
 *
 * Failed requests are requests that fail to receive a complete response from
 * the server due to, e.g., TCP timeouts, SSL failures, connection closures, etc.
 * 
 * Refer to the NRNetworkFailureCode enum for failure type symbolic names.
 * The failure codes you pass into this method should correlate to Apple's documented
 * NSURLConnection failure codes:
 * http://developer.apple.com/library/ios/#documentation/Cocoa/Reference/Foundation/Miscellaneous/Foundation_Constants/Reference/reference.html#//apple_ref/doc/uid/TP40003793-CH3g-SW40
 *******************************************************************************/

+ (void)noticeNetworkFailureForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                         withTimer:(NRTimer* _Null_unspecified)timer
                    andFailureCode:(NSInteger)iOSFailureCode;

/*******************************************************************************
 * Manually record a failed transactional network request.
 *      double startTime:
 *          A double that captures the start time of the request.
 *      double endTime:
 *          A double that captures the end time of the request.
 *******************************************************************************/

+ (void)noticeNetworkFailureForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                         startTime:(double)startTime
                           endTime:(double)endTime
                    andFailureCode:(NSInteger)iOSFailureCode;

/*******************************************************************************
 * Manually record a failed transactional network request whose distributed trace
 * the caller owns.
 *
 * Pass the trace context returned by +generateDistributedTracingContext (or its
 * `id` / `guid` / `trace.id` entries) so the resulting MobileRequestError event is
 * reported against that trace instead of a natively generated one. Cross-platform
 * agents that both make and report the request should use these overloads; native
 * instrumentation does not need them.
 *
 * W3C headers (traceparent / tracestate) are also accepted, for callers that only
 * have the wire representation.
 *******************************************************************************/

+ (void)noticeNetworkFailureForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                         withTimer:(NRTimer* _Null_unspecified)timer
                      traceHeaders:(NSDictionary* _Nullable)traceHeaders
                    andFailureCode:(NSInteger)iOSFailureCode;

+ (void)noticeNetworkFailureForURL:(NSURL* _Null_unspecified)url
                        httpMethod:(NSString* _Null_unspecified)httpMethod
                         startTime:(double)startTime
                           endTime:(double)endTime
                      traceHeaders:(NSDictionary* _Nullable)traceHeaders
                    andFailureCode:(NSInteger)iOSFailureCode;

/*******************************************************************************
 * Generates Distributed Tracing headers for use if not
 * automatically instrumenting network connections
 *******************************************************************************/
+ (NSDictionary<NSString*,NSString*>* _Nonnull)generateDistributedTracingHeaders;

/*******************************************************************************
 * Generates a new distributed trace and returns everything needed to both
 * propagate and report it, in one dictionary:
 *
 *   traceparent, tracestate    W3C headers to set on the outbound request
 *   trace.id, id, guid         the trace's identity, to hand back through the
 *                              traceHeaders: parameter of
 *                              +noticeNetworkRequestForURL:... or
 *                              +noticeNetworkFailureForURL:...
 *
 * Prefer this over +generateDistributedTracingHeaders when the caller both makes
 * the request and reports it -- a cross-platform agent, say. One call yields one
 * trace, and the returned identity is applied to the reported event directly,
 * rather than being recovered by re-parsing the W3C headers.
 *
 * Equivalent to the Android agent's TraceContext: -asTraceAttributes plus
 * -getHeaders, from a single trace.
 *******************************************************************************/
+ (NSDictionary<NSString*,NSString*>* _Nonnull)generateDistributedTracingContext;

/*******************************************************************************
 * Add a NSArray of NSStrings of the header
 * fields you want added to network events
 *******************************************************************************/ 
+  (void)addHTTPHeaderTrackingFor:(NSArray<NSString*>*_Nonnull)headers;

/*******************************************************************************
 * Returns the NSArray of NSStrings of the header
 * fields that were added to network events
 *******************************************************************************/
+ (NSArray<NSString*>* _Nonnull)httpHeadersAddedForTracking;

#pragma mark - Recording custom events

/*!
 Records a event.
 @param eventType is the new event type attributed to the event.
 @param attributes A NSDictionary of attributes associated with the event. Attributes should have NSString keys and NSString or NSNumber values, this include boolean support with NSNumbers. (@YES/@NO)
 @return YES if successfully added event, NO if failed with error in log.

 @note Events are transmitted at the end of the application session. Each event will include all global attributes defined at the end of the session.
   If a session runs for more than `maxEventBufferTime` seconds, events will be transmitted mid-session and include all global attributes defined at the time of transmission.
 */

+ (BOOL) recordCustomEvent:(NSString* _Nonnull)eventType
                attributes:(NSDictionary* _Nullable)attributes;

/*!
 Records a event.
 @param eventType is the new event type attributed to the event.
 @param name adds a attribute 'name' to the event's attributes that will be used by the New Relic UI for display.
    Using this field is the same as adding an additional attribute to the attributes dictionary with the key 'name'.
 @param attributes A NSDictionary of attributes associated with the event. Attributes should have NSString keys and NSString or NSNumber values, this include boolean support with NSNumbers. (@YES/@NO)
 @return YES if successfully added event, NO if failed with error in log.
 @note Events are transmitted at the end of the application session. Each event will include all global attributes defined at the end of the session.
 If a session runs for more than `maxEventBufferTime` seconds, events will be transmitted mid-session and include all global attributes defined at the time of transmission.
 */

+ (BOOL) recordCustomEvent:(NSString* _Nonnull)eventType
                      name:(NSString* _Nullable)name
                attributes:(NSDictionary* _Nullable)attributes ;

/*!
 * Record a MobileBreadcrumb event
 * @param name identifying name of the breadcrumb
 * @return YES if successfully added event, no if failed with error in log.
 */

+ (BOOL) recordBreadcrumb:(NSString* _Nonnull)name
               attributes:(NSDictionary* _Nullable)attributes;

/*!
 * Manually set the currently-displayed view (screen).
 *
 * Marks `name` as the current view using a browser route-change model: the previously set current
 * view is closed out first -- that visit has ended, so its "MobileView" event is recorded now, with
 * its timeVisibleMs -- and then `name` becomes current with the prior view recorded as its referrer
 * (previousView). Breadcrumbs and MobileView events recorded while `name` is current carry it as
 * currentView.
 *
 * One MobileView event is recorded per visit, when the view is closed out rather than when it is
 * set: a visit cannot be described until it has ended. `name` therefore produces its event on the
 * *next* setCurrentView: call, or when the app is backgrounded, whichever comes first.
 *
 * Use this when automatic instrumentation does not capture a view correctly, to rename views for
 * business reasons, or to name cross-platform (e.g. React Native) screens that would otherwise
 * collapse to a single generic host view controller.
 *
 * Requires NRFeatureFlag_ManualViews to be enabled. Independent of NRFeatureFlag_AutomaticViews.
 *
 * @param name The display name of the view (screen). Must be a non-empty string.
 * @param viewClass The type backing the view (e.g. the React Native component's name), reported as
 *        the MobileView event's viewClass. An empty string reports `name` instead.
 * @param uiFramework The UI framework the view is built with, reported as the MobileView event's
 *        uiFramework: "ReactNative", "Flutter", "Capacitor", "Cordova", "MAUI", or "Manual" for a
 *        native screen. An empty string reports "Manual". The event is gated by
 *        NRFeatureFlag_ManualViews whatever framework it names.
 * @param attributes Optional custom attributes merged into this view's MobileView event -- which is
 *        recorded when the view is closed out, so they are held until then. Reserved keys
 *        (viewClass, viewName, viewInstanceId, previousView, previousViewInstanceId, uiFramework,
 *        loadTimeMs, loadTimeUnavailableReason, timeVisibleMs) are dropped.
 */
+ (void) setCurrentView:(NSString* _Nonnull)name
              viewClass:(NSString* _Nonnull)viewClass
            uiFramework:(NSString* _Nonnull)uiFramework
             attributes:(NSDictionary* _Nullable)attributes;

/*!
 * Marks the start of loading the next manually-set view, so it gets a "timeToInitialDisplay"
 * baseline the way automatically-tracked views do.
 *
 * Call it where the work of building the screen begins — the navigation action, the start of the
 * fetch — and the next setCurrentView: closes it:
 *
 *     [NewRelic beginViewLoad];                        // user tapped through to the screen
 *     ... build it, fetch it ...
 *     [NewRelic setCurrentView:@"ProductDetail"                    // it is now on screen
 *                    viewClass:@"ProductDetail"
 *                  uiFramework:@"Manual"
 *                   attributes:nil];
 *
 * Optional, and only useful for manual views. The agent cannot observe a manual view's lifecycle:
 * setCurrentView: is called when the screen is already showing, so without this the load start and
 * the appear instant are the same and the baseline would be identically zero. Rather than record a
 * zero — which counts as a real value in every percentile and cannot be told apart from a genuinely
 * instant load — the agent records no baseline for manual views unless you call this.
 *
 * It also sets the origin for markViewTiming: on that view, so "timeToFullDisplay" measured after a
 * beginViewLoad encloses the baseline and "timeToFullDisplay" minus "timeToInitialDisplay" is the
 * interval the screen looked finished but was not. Without it, marks measure from the setCurrentView:
 * instant instead, and the view has no baseline to compare them against.
 *
 * The next setCurrentView: consumes the start. If that call comes more than 10 minutes later, the
 * start is ignored, as if this method had not been called. Calling this twice before a
 * setCurrentView: keeps only the later start.
 *
 * Requires NRFeatureFlag_ManualViews to be enabled.
 */
+ (void) beginViewLoad;

/*!
 * Records how long something took on the current view, as a "MobileViewTiming" event.
 *
 * The duration is measured from the moment the runtime began building the current view until now,
 * which is what screen-timing metrics such as Time to Full Display and Time to Interactive actually
 * are. Call it at the point the screen genuinely reached that state:
 *
 *     // after the real content, not the placeholder, is on screen
 *     [NewRelic markViewTiming:@"timeToFullDisplay"];
 *
 * That is the same origin the agent measures its own "timeToInitialDisplay" from, which is the point:
 * the two intervals share a start, so the mark encloses the baseline and
 * "timeToFullDisplay" minus "timeToInitialDisplay" is the interval during which the screen looked
 * finished but was not.
 *
 * When the agent has no trustworthy construction start for the view — the screen resurfaced without
 * being rebuilt, a tab was selected, the agent started mid-construction, or a manual view's
 * beginViewLoad was never called — the duration is measured from the appear instant instead, and is
 * therefore short by however long that screen took to build. Such a view also has no
 * "timeToInitialDisplay" row, so the two cannot be wrongly subtracted; to tell the cases apart, check
 * the "MobileView" appear event for the same viewInstanceId, which carries loadTimeMs exactly when a
 * construction start was available and loadTimeUnavailableReason when it was not.
 *
 * The event carries the current view's viewName and viewInstanceId, so it joins back to that
 * specific visit, and previousView, so timings can be compared by the route taken into the screen.
 *
 * "timeToInitialDisplay" is recorded by the agent and is reserved; it cannot be used here.
 *
 * Requires NRFeatureFlag_AutomaticMobileViews or NRFeatureFlag_ManualMobileViews.
 *
 * @param name What was timed, e.g. @"timeToFullDisplay". Non-empty, at most 128 characters.
 * @return YES if the timing was recorded. NO if view tracking is disabled, no view is currently
 *         being tracked (there is no start point to measure from — use
 *         recordViewTiming:milliseconds: instead), the name is invalid or reserved, or too many
 *         timings have already been recorded for this view.
 */
+ (BOOL) markViewTiming:(NSString* _Nonnull)name;

/*!
 * Records a "MobileViewTiming" event with a duration you have already measured.
 *
 * Use this when the current view's appear time is not the right starting point — a prefetch that
 * began before navigation, or a duration measured by your own code or another SDK:
 *
 *     [NewRelic recordViewTiming:@"timeToFirstByte" milliseconds:214];
 *
 * Unlike markViewTiming:, this succeeds even when no view is being tracked; the event is simply
 * recorded without view identity.
 *
 * Because you measured the interval, the agent cannot say which instant it started from. Do not
 * subtract "timeToInitialDisplay" from such a row unless you know you measured from the same start.
 *
 * Requires NRFeatureFlag_AutomaticMobileViews or NRFeatureFlag_ManualMobileViews.
 *
 * @param name What was timed. Non-empty, at most 128 characters. "timeToInitialDisplay" is reserved.
 * @param milliseconds The duration in milliseconds. Must be finite, not negative, and at most
 *        600000 (10 minutes) — a larger value usually means seconds were passed by mistake.
 * @return YES if the timing was recorded, NO if it was rejected.
 */
+ (BOOL) recordViewTiming:(NSString* _Nonnull)name milliseconds:(double)milliseconds;

/*******************************/
/** Session flow diagrams     **/
/*******************************/

#pragma mark - Session flow diagrams

/*!
 * Mermaid flowchart of the screens visited this session and the transitions between them.
 *
 * Every MobileView event carries both ends of a transition -- `viewName` (where the user landed) and
 * `previousView` (where they came from) -- so the diagram is an aggregation over those pairs, with
 * no ordering heuristics. Screens are labelled with their MobileViewTiming medians and lie window
 * (or average loadTime), slow and lying screens are highlighted, each arrow carries the cost of
 * landing along that route, and a route the user backed out along is drawn dashed.
 *
 * The output is Mermaid source, not an image: paste it into GitHub, Confluence, or a PR description,
 * or render it in a WKWebView with mermaid.js (see the Session Diagram screen in NRTestApp). It is
 * byte-identical to what `scripts/mobileview_flow.py` draws from the same session's events.
 *
 * Accumulation is active whenever NRFeatureFlag_AutomaticMobileViews or
 * NRFeatureFlag_ManualMobileViews is enabled -- the same flags that produce the events -- and costs
 * nothing when both are off.
 *
 * @return Mermaid source, or nil when no transition has been recorded yet (view tracking is
 *         disabled, or only one screen has appeared so far).
 */
+ (NSString* _Nullable) currentSessionFlowDiagram;

/*!
 * As +currentSessionFlowDiagram, with control over what is drawn.
 *
 * @param options Rendering options; pass nil for the defaults. See NRSessionFlowDiagramOptions.
 */
+ (NSString* _Nullable) currentSessionFlowDiagramWithOptions:(NRSessionFlowDiagramOptions* _Nullable)options;

/*!
 * Mermaid gantt of this session: one row per screen, one bar per visit, the load window drawn before
 * each bar and timing marks as diamonds, on one time axis from the start of the session. The same
 * chart as `scripts/mobileview_flow.py --timeline`.
 *
 * @param options Rendering options; pass nil for the defaults (the first 25 visits). See
 *        NRSessionFlowDiagramOptions.
 * @return Mermaid source, or nil when no visit has been recorded yet.
 */
+ (NSString* _Nullable) currentSessionTimelineWithOptions:(NRSessionFlowDiagramOptions* _Nullable)options;

/*!
 * Session ids that have a finished diagram and timeline, oldest first.
 *
 * A session's diagram is archived when the session ends -- the same moment the MobileSession event is
 * created -- so a diagram remains readable after the session it describes has rolled. The most
 * recent few are kept; older ones are discarded.
 */
+ (NSArray<NSString*>* _Nonnull) archivedFlowDiagramSessionIds;

/*!
 * Mermaid flowchart for a session that has already ended.
 *
 * @param sessionId A session id from +archivedFlowDiagramSessionIds.
 * @param options Rendering options; pass nil for the defaults.
 * @return Mermaid source, or nil when that session has no archived diagram.
 */
+ (NSString* _Nullable) flowDiagramForSessionId:(NSString* _Nonnull)sessionId
                                        options:(NRSessionFlowDiagramOptions* _Nullable)options;

/*!
 * Mermaid gantt for a session that has already ended.
 *
 * @param sessionId A session id from +archivedFlowDiagramSessionIds.
 * @param options Rendering options; pass nil for the defaults.
 * @return Mermaid source, or nil when that session has no archived timeline.
 */
+ (NSString* _Nullable) timelineForSessionId:(NSString* _Nonnull)sessionId
                                     options:(NRSessionFlowDiagramOptions* _Nullable)options;

/*!
 * Records a JavaScript error as a MobileJSError custom event.
 *
 * This method is intended for use by hybrid frameworks (like React Native) to report JavaScript errors.
 * These errors are routed to a new EventType: MobileJSError instead of the standard MobileHandledException pipeline.
 *
 * @param name The type of JS error (e.g., TypeError, ReferenceError).
 * @param message The error message.
 * @param stackTrace The full JS stack trace string.
 * @param isFatal Boolean indicating if the error caused a crash/hang in the JS engine.
 * @param additionalAttributes Optional dictionary of custom metadata to attach to the event.
 *        Attributes should have NSString keys and NSString or NSNumber values.
 * @return YES if successfully added event, NO if failed with error in log.
 *
 * @note Explicit parameters (name, message, stackTrace, isFatal) take precedence
 *       over any identical keys found in additionalAttributes.
 */
+ (BOOL) recordJavascriptError:(NSString* _Nonnull)name
                       message:(NSString* _Nonnull)message
                    stackTrace:(NSString* _Nonnull)stackTrace
                       isFatal:(BOOL)isFatal
          additionalAttributes:(NSDictionary* _Nullable)additionalAttributes;

#pragma mark - Configuring event collection

/*!
 Change the maximum length of time before the SDK sends queued events to New Relic.

 @param seconds The number of seconds to wait before sending any events to New Relic.

 The default timeout before sending events is 60 seconds. If the user
 keeps your app open for longer than that, any stored events will be transmitted and the timer resets.

 @note The allowed range is 60 to 600 seconds. Values outside this range will be reset to the nearest bound and a warning will be logged.

 @note events transmitted before the end of session will not have a `sessionDuration` attribute.
 */
+ (void) setMaxEventBufferTime:(unsigned int)seconds;


/*!
 Change the maximum number of events that will be stored in memory.

 @param size the maximum number of events to store in memory

 By default the SDK will store up to 1000 events in memory. If more events are
  recorded before `maxEventBufferTime` seconds elapse, events are sampled using
  a Reservoir Sampling algorithm. http://en.wikipedia.org/wiki/Reservoir_sampling
 If `maxEventBufferTime` seconds elapse, the existing event buffer will be transmitted and then emptied.

 @note The minimum allowed value is 64. Values lower than 64 will be reset to 64 and a warning will be logged. Values above 1000 are allowed but not recommended; a warning will be logged.
 */
+ (void) setMaxEventPoolSize:(unsigned int)size;

/*!
 Change the maximum size in megabytes that the agent will store for offline storage.
 
 @param megabytes the maximum size in mega bytes of offline storage that can be stored in the local file system
 
 By default the SDK will store up to 100 MB worth of offline payloads in the local file system.
 */

+ (void) setMaxOfflineStorageSize:(unsigned int)megabytes;

#pragma mark - Tracking global attributes

/*!
 Records an attribute that will be added to all events in this app install.
 Attributes are maintained across sessions and endure until removed or modified.
 
  @param name The name of the attribute
  @param value The value associated with the attribute; either an NSString* or NSNumber*, including boolean support with NSNumbers. (@YES/@NO)
  @return YES if successfully set attribute value, NO if failed with error in log.
 
  @note The SDK limits you to storing 64 named attributes. Adding more than 64 will fail and return NO.
 */

+ (BOOL) setAttribute:(NSString* _Nonnull)name
                value:(id _Nonnull) value;

/*!
 Increments the value of the named attribute by 1.
 
 @param name The name of the attribute
 @return YES if successfully modified attribute value, NO if failed with error in log.
 
 @note This method will create an attribute with value 1 if the attribute does not exist. 
 @note Calling incrementAttribute on an attribute with a NSString* value is an error and will not alter the value of the attribute.
 */
+ (BOOL) incrementAttribute:(NSString* _Nonnull)name;

/*!
 Increments the value of the named attribute by the supplied amount.
 
 @param name The name of the attribute
 @param amount Numeric value to add to the attribute
 @return YES if successfully modified attribute value, NO if failed with error in log.
 
 @note This method will create an attribute with value 'amount' if the attribute does not exist.
 @note Calling incrementAttribute on an attribute with a NSString* value is an error and will not alter the value of the attribute.
 */
+ (BOOL) incrementAttribute:(NSString* _Nonnull)name
                      value:(NSNumber* _Nonnull)amount;

/*!
 Sets the value of the attribute 'userId' to the supplied string.
 
 @param userId the identifier for the user
 @return  YES if successfully set attribute value, NO if failed with error in log.

 @note Set to NULL or change userId to start a new session.

 */
+ (BOOL) setUserId:(NSString* _Nullable)userId;

/*!
 Removes the named attribute.
 
 @param name The name of the attribute to remove
 @return YES if successfully removed attribute, NO if failed with error in log.
 
 @note removing an attribute will remove it from all events that have been recorded but not yet sent to New Relic's server.
 */
+ (BOOL) removeAttribute:(NSString* _Nonnull)name;

/*!
 Removes all defined attributes.
 
 @return YES if successfully removed attributes, NO if failed with error in log.
 
 @note removing attributes will remove them from all events that have been recorded but not yet sent to New Relic's server.
 */
+ (BOOL) removeAllAttributes;


#pragma mark - Handled Exceptions


/*!
 * Record a caught exception
 * @param exception the caught exception to record
 *
 */
+ (void) recordHandledException:(NSException* _Nonnull)exception;
/*!
 *  Record a caught exception and add custom attributes.
 * @param exception the caught exception to record.
 * @param attributes attributes that will be appended to the handled exception event created in insights.
 */
+ (void) recordHandledException:(NSException* _Nonnull)exception
           withAttributes:(NSDictionary* _Nullable)attributes;

+ (void) recordHandledExceptionWithStackTrace:(NSDictionary* _Nonnull)exceptionDictionary;

#pragma mark - Handled Errors


/*!
 * Record an Error. This will be presented along side handled exceptions.
 * @param error the error to record. It can be a swift error or an Objective-C NSError.
 */
+ (void) recordError:(NSError* _Nonnull)error;

/*!
 * Record an Error. This will be presented along side handled exceptions.
 * @param error the error to record. It can be a swift error or an Objective-C NSError.
 * @param attributes a dictionary of attributes that will be appended to the handled exception event created in insights.
 */

+ (void) recordError:(NSError* _Nonnull)error
          attributes:(NSDictionary* _Nullable)attributes;


#pragma mark - Session Replay Masking

/*!
 * Adds a view class to be masked during session replay.
 * All instances of the specified class will have their text content masked. Subclasses are not matched;
 * register each class you want masked.
 * The values added using this function will be added to the ones returned by the server.
 * <p>
 * Example: addSessionReplayMaskViewClass("UILabel")
 *
 * @param viewClassName The class name of the view to mask, as returned by String(describing:) for Swift
 * classes (a module prefix such as "MyApp.CardView" is accepted)
 * @return true if the view class was successfully added to the mask list
 */
+ (BOOL) addSessionReplayMaskViewClass:(NSString*_Nonnull) viewClassName;

/*!
 * Adds a view class to be explicitly unmasked during session replay.
 * This is useful for excluding specific subclasses from a broader masking rule.
 * The values added using this function will be replaced by the ones returned by the server.
 * <p>
 * Example: addSessionReplayUnmaskViewClass("UIButton")
 *
 * @param viewClassName The class name of the view to unmask, as returned by String(describing:) for Swift
 * classes (a module prefix such as "MyApp.CardView" is accepted)
 * @return true if the view class was successfully added to the unmask list
 */
+ (BOOL) addSessionReplayUnmaskViewClass:(NSString*_Nonnull) viewClassName;

/*!
 * Adds an accessibility identifier to be masked during session replay.
 * All views with the specified accessibility identifier will have their text content masked.
 * The values added using this function will be added to the ones returned by the server.
 * <p>
 * Example: addSessionReplayMaskedAccessibilityIdentifier("private")
 *
 * @param identifier The tag value to mask
 * @return true if the view tag was successfully added to the mask list
 */
+ (BOOL) addSessionReplayMaskedAccessibilityIdentifier:(NSString*_Nonnull) identifier;

/*!
 * Adds an accessibility identifier to be explicitly unmasked during session replay.
 * This is useful for excluding specific views from a broader masking rule.
 * The values added using this function will be replaced by the ones returned by the server.
 * <p>
 * Example: addSessionReplayUnmaskedAccessibilityIdentifier("public_info")
 *
 * @param identifier The tag value to unmask
 * @return true if the view tag was successfully added to the unmask list
 */
+ (BOOL) addSessionReplayUnmaskedAccessibilityIdentifier:(NSString*_Nonnull) identifier;

/*!
 * Manually start session replay recording.
 *
 * When called, session replay will begin recording regardless of sampling rate.
 * Recording will continue until pauseReplay() is called or the session ends.
 * If called while already recording this call is ignored.
 *
 * @return YES if recording was started, NO if already recording or replay is disabled
 */
+ (BOOL) recordReplay;

/*!
 * Manually pause session replay recording.
 *
 * Stops the current recording session. If called while not recording, this call is ignored.
 * This pauses frame collection regardless of the sampling mode (including error-only sampling).
 * To resume recording, call recordReplay().
 *
 * @return YES if recording was paused, NO if not recording or replay is disabled
 */
+ (BOOL) pauseReplay;

@end

#ifdef __cplusplus
}
#endif

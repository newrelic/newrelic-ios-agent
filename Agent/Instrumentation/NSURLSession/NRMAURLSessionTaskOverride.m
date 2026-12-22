//
//  NRURLSessionTaskOverride.m
//  NewRelicAgent
//
//  Created by Bryce Buchanan on 3/20/14.
//  Copyright © 2023 New Relic. All rights reserved.
//

#import "NRMAURLSessionTaskOverride.h"
#import "NRMAURLSessionOverride.h"
#import "NRTimer.h"
#import "NRMAMethodSwizzling.h"
#import <objc/runtime.h>
#import "NRLogger.h"
#import "NRMAHTTPUtilities.h"
#import "NRMANetworkFacade.h"
#import "NRMAFlags.h"
#import "NRConstants.h"
#import "NRMAInFlightTraces.h"

// How long after a handled task completes its trace may stay in flight, for the app's completion
// handler or delegate to run and end it.
#define kNRMAInFlightTraceCompletionGrace (5 * NSEC_PER_SEC)

static IMP NRMAOriginal__resume;
static IMP NRMAOriginal__urlSessionTask_SetState;
static Class __NRMAConcreteClass;

@implementation NRMAURLSessionTaskOverride

static const NSString* lock = @"com.newrelic.urlsessiontask.instrumentation.lock";
+ (void) instrumentConcreteClass:(Class)clazz
{
    // Instrument NSURLSessionTask resume.
    // we can avoid a synchronization block if we check to make sure it's nil first!
    if (clazz && NRMAOriginal__resume == nil) {
        //replace NSURLSessionTask -resume method
        @synchronized(lock) {
            if ([clazz instancesRespondToSelector:@selector(resume)] && NRMAOriginal__resume == nil) {
                
                __NRMAConcreteClass = clazz; //save the class we swizzled so we can de-swizzle
                
                NRMAOriginal__resume = NRMASwapImplementations(clazz, @selector(resume), (IMP)NRMAOverride__resume);
            }
        }
    }
    
    // We'll only instrument setState if the user enables Swift async URLSession support.
    if (![NRMAFlags shouldEnableSwiftAsyncURLSessionSupport]) return;

    // In iOS 13+ we instrument NSURLSessionTask:setState
    if (@available(iOS 13, tvOS 13, *)) {
        // Instrument NSURLSession setState
        if (clazz && NRMAOriginal__urlSessionTask_SetState == nil) {
            //replace NSURLSessionTask -setState: method
            @synchronized(lock) {
                if ([clazz instancesRespondToSelector:@selector(setState:)] && NRMAOriginal__urlSessionTask_SetState == nil) {
                    
                    __NRMAConcreteClass = clazz; //save the class we swizzled so we can de-swizzle
                    
                    NRMAOriginal__urlSessionTask_SetState = NRMASwapImplementations(clazz, @selector(setState:), (IMP)NRMAOverride__urlSessionTask_SetState);
                }
            }
        }
    }
}

+ (void) deinstrument
{
    if (NRMAOriginal__resume != nil) {
        if (sizeof(__NRMAConcreteClass) == sizeof(Class)) {
            //verify __NRConcreteClass is a Class struct
            Class clazz = __NRMAConcreteClass;
            NRMASwapImplementations(clazz, @selector(resume), (IMP)NRMAOriginal__resume);

            NRMAOriginal__resume = nil;
        }
    }
    
    // In iOS 13+ we instrument NSURLSessionTask:setState
    if (@available(iOS 13, tvOS 13, *)) {
        if (NRMAOriginal__urlSessionTask_SetState != nil) {
            if (sizeof(__NRMAConcreteClass) == sizeof(Class)) {
                //verify __NRConcreteClass is a Class struct
                Class clazz = __NRMAConcreteClass;
                NRMASwapImplementations(clazz, @selector(setState:), (IMP)NRMAOriginal__urlSessionTask_SetState);

                NRMAOriginal__urlSessionTask_SetState = nil;
            }
        }
    }
}

// Currently we support NSURLSessionDataTask, NSURLSessionDownloadTask, and NSURLSessionUploadTask.
+ (bool) isSupportedTaskType:(NSURLSessionTask*) task {
    return [task isKindOfClass:[NSURLSessionDataTask class]] || [task isKindOfClass:[NSURLSessionDownloadTask class]] || [task isKindOfClass:[NSURLSessionUploadTask class]];
}

@end

void NRMAOverride__resume(id self, SEL _cmd)
{
    if (((NSURLSessionTask*)self).state == NSURLSessionTaskStateSuspended) {

        // The only state resume will start a task is from Suspended.
        // and since we are only instrumenting NSURLSessionUploadTask and
        // NSURLSessionDataTask we only need to start a new timer on this transmission
        // since those two restart if they are suspended.

        NRMA__setTimerForSessionTask(self, [NRTimer new]);
    }
    //call original method
    ((void(*)(id,SEL))NRMAOriginal__resume)(self,_cmd);
}

// This is the only way we have right now to record an swift async await web request.
void NRMAOverride__urlSessionTask_SetState(NSURLSessionTask* task, SEL _cmd, NSURLSessionTaskState newState)
{
    @synchronized(lock) {
        @synchronized(task) {
            if ([NRMAURLSessionTaskOverride isSupportedTaskType: task]) {

                NSNumber *isHandled = objc_getAssociatedObject(task, NRMAHandledRequestKey);

                if (isHandled != nil && [isHandled boolValue]) {
                    if (newState == NSURLSessionTaskStateCompleted) {
                        // Backstop for a task whose completion no hook records, e.g. one with its
                        // own task delegate, whose payload lives as long as the app holds the task.
                        // Reads an associated object only, leaving the request itself alone (see
                        // the note on the async branch below).
                        id inFlightTrace = [NRMAHTTPUtilities inFlightTraceForRequest:task.originalRequest];
                        if (inFlightTrace != nil) {
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kNRMAInFlightTraceCompletionGrace),
                                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                [NRMAInFlightTraces traceFinished:inFlightTrace];
                            });
                        }
                    }
                    if (NRMAOriginal__urlSessionTask_SetState!= nil) {
                        // Call original setState function.
                        ((void(*)(NSURLSessionTask *,SEL,NSURLSessionTaskState))NRMAOriginal__urlSessionTask_SetState)(task, _cmd, newState);
                    }
                    return;
                }

                NSURLRequest  *currentRequest = task.currentRequest;

                if(currentRequest == nil) {
                    return;
                }

                NSURL *url = [currentRequest URL];
                if (url != nil) {

                    if (newState == NSURLSessionTaskStateCompleted) {
                        // The task has finished. Do NOT create a mutable copy of, or attach
                        // associated objects to, the task's request here. At completion CFNetwork
                        // may be concurrently serializing that same request's header dictionary
                        // into the shared URL cache (com.apple.CFNetwork.CacheDB-write queue).
                        // NSURLRequest header dictionaries are not thread-safe, so mutating/copying
                        // them here races with CFNetwork's cache write and can leave a dangling
                        // object that CFNetwork later walks into (CFGetTypeID crash). Injecting
                        // distributed-tracing headers at completion is also pointless because the
                        // request has already been sent. Only read immutable snapshots to record.
                        NSData *data = NRMA__getDataForSessionTask(task);
                        NSURLResponse *response = task.response;
                        NSError *taskError = task.error;
                        // Read before recording detaches it. The awaiting caller resumes later on
                        // its own executor, out of reach, so the trace ends at completion.
                        id inFlightTrace = [NRMAHTTPUtilities inFlightTraceForRequest:task.originalRequest];

                        NRMA__recordTask(task, data, response, taskError);
                        [NRMAInFlightTraces traceFinished:inFlightTrace];
                    } else if ([currentRequest isKindOfClass:[NSMutableURLRequest class]] &&
                               [currentRequest valueForHTTPHeaderField:W3C_DISTRIBUTED_TRACING_PARENT_HEADER_KEY] == nil) {
                        // The task is starting and its request carries no trace yet: add the
                        // distributed-tracing headers and attach the payload they came from, so the
                        // MobileRequest event reports the trace that goes out on the wire.
                        //
                        // CFNetwork calls -setState: from inside -dataTaskWithRequest: and the other
                        // task factories, before NRMAURLSessionOverride marks the task handled. Those
                        // factories put their own trace on the request first; replacing it here would
                        // send this trace while the factory attaches its own payload for the event.
                        // The traceparent check also keeps later state changes from starting another
                        // trace. Only the task's own mutable request reaches the wire: headers added to
                        // a copy would be dropped, and a payload attached for them would match nothing.
                        NSMutableURLRequest* mutableRequest = [NRMAHTTPUtilities addCrossProcessIdentifier:currentRequest];
                        if([NRMAFlags shouldEnableNewEventSystem]){
                            NRMAPayload* payload = [NRMAHTTPUtilities addConnectivityHeaderNRMAPayload:mutableRequest];
                            [NRMAHTTPUtilities attachNRMAPayload:payload
                                                          to:task.originalRequest];
                        } else {
                            NRMAPayloadContainer* payload = [NRMAHTTPUtilities addConnectivityHeader:mutableRequest];
                            [NRMAHTTPUtilities attachPayload:payload
                                                          to:task.originalRequest];
                        }
                    }
                }
            }
        }
    }
    if (NRMAOriginal__urlSessionTask_SetState!= nil) {
        // Call original setState function.
        ((void(*)(NSURLSessionTask *,SEL,NSURLSessionTaskState))NRMAOriginal__urlSessionTask_SetState)(task, _cmd, newState);
    }
}



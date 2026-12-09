//  Copyright © 2026 New Relic. All rights reserved.

#ifndef LIBMOBILEAGENT_VIEWEVENT_HPP
#define LIBMOBILEAGENT_VIEWEVENT_HPP

#include <Analytics/AnalyticEvent.hpp>
#include <Analytics/EventDeserializer.hpp>

namespace NewRelic {
    /*
     * MobileView and MobileViewTiming: one class, the event type a constructor parameter, so
     * EventDeserializer dispatches on __kNRMA_RET_mobileView / __kNRMA_RET_mobileViewTiming
     * rather than a static member as for UserActionEvent.
     */
    class ViewEvent : public AnalyticEvent {
        friend class EventManager;
        friend class EventDeserializer;
    protected:
        ViewEvent(const char* eventType,
                  unsigned long long timestamp_epoch_millis,
                  double session_elapsed_time_sec,
                  AttributeValidator& attributeValidator);

    public:
        virtual void put(std::ostream& os) const;
    };
}

#endif //LIBMOBILEAGENT_VIEWEVENT_HPP

/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* MacGacha — https://github.com/deruta74/MacGacha */
#import <OSLog/OSLog.h>
#include <pthread.h>
#include <unistd.h>

/* The producer and detached reader each own one reference. A pending
 * query never borrows the renderer, synchronizer or Wine stream. */
struct mg_reader { int references, quit, feedback; };

static void mg_reader_release(struct mg_reader *reader)
{
    if (!__atomic_sub_fetch(&reader->references, 1, __ATOMIC_ACQ_REL)) free(reader);
}

/* Diagnostic only. Never enumerate logs on the producer. A slow poll
 * disqualifies this source for feedback even if local CPU cost is low. */
static void *mg_av_read_logs(void *handle)
{
    struct mg_reader *reader = handle;
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    unsigned stable = 0;

    pthread_detach(pthread_self());
    pthread_setname_np("MacGacha audio diagnostics");
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    @autoreleasepool
    {
        OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:NULL];
        NSPredicate *predicate = [NSPredicate predicateWithFormat:@"subsystem == %@", @"com.apple.coremedia"];
        NSTimeInterval since = [NSDate timeIntervalSinceReferenceDate];
        while (!__atomic_load_n(&reader->quit, __ATOMIC_ACQUIRE))
        @autoreleasepool
        {
            NSTimeInterval until = [NSDate timeIntervalSinceReferenceDate];
            NSDate *date = [NSDate dateWithTimeIntervalSinceReferenceDate:since];
            uint64_t poll = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), now, cost;
            OSLogEnumerator *entries = [store entriesEnumeratorWithOptions:0 position:[store positionWithDate:date]
                                                                 predicate:predicate error:NULL];
            int result = MG_NONE;
            unsigned i;
            BOOL slow;
            for (OSLogEntry *entry in entries)
            {
                NSTimeInterval timestamp = entry.date.timeIntervalSinceReferenceDate;
                int event;
                if (timestamp < since || timestamp >= until) continue;
                event = mg_classify(entry.composedMessage.UTF8String);
                if (event > result) result = event;
                if (result == MG_LOW || __atomic_load_n(&reader->quit, __ATOMIC_ACQUIRE) ||
                    clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - poll > 1000000000ULL) break;
            }
            since = until;
            now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            cost = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu;
            slow = !entries || now - poll > 1000000000ULL || cost > 250000000;
            if (slow || now - start >= 60000000000ULL)
            {
                fprintf(stderr, "macgacha-surround: feedback=%s poll-ms=%.1f thread-cpu-ms/min=%.2f\n",
                        slow ? "disabled" : "active", (now - poll) / 1e6,
                        (double)cost * 60000 / (now - start + 1));
                start = now;
                cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
            }
            if (slow)
            {
                __atomic_store_n(&reader->feedback, MG_DISABLED, __ATOMIC_RELEASE);
                break;
            }
            if (result == MG_NONE) result = MG_MISSING;
            __atomic_fetch_max(&reader->feedback, result, __ATOMIC_RELEASE);
            stable = result == MG_STEADY || result == MG_MISSING ? stable + 1 : 0;
            for (i = 0; i < (stable >= 5 ? 40 : 15); i++)
            {
                if (__atomic_load_n(&reader->quit, __ATOMIC_ACQUIRE)) break;
                usleep(50000);
            }
        }
    }
    mg_reader_release(reader);
    return NULL;
}

int mg_av_feedback(void *handle)
{
    struct mg_av *av = handle;
    if (!av->reader)
    {
        pthread_t thread;
        struct mg_reader *reader = calloc(1, sizeof(*reader));
        if (!reader) return MG_DISABLED;
        reader->references = 2;
        if (pthread_create(&thread, NULL, mg_av_read_logs, reader))
        {
            free(reader);
            return MG_DISABLED;
        }
        av->reader = reader;
    }
    return __atomic_exchange_n(&av->reader->feedback, MG_NONE, __ATOMIC_ACQ_REL);
}

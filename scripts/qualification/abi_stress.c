/*
 * Synthetic stress of the Swoop core through its C ABI, as the app uses it.
 * Offline and deterministic: virtual time, synthetic frames, no capture.
 *
 *   abi_stress cycles <n>             n start/stop cycles (alternating a fresh
 *                                     engine and a reused engine with a new scope)
 *   abi_stress session <seconds> <fps> one long session of virtual time with
 *                                     typing, scrolling, static, spinner, resize,
 *                                     release-on-idle and a slow model consumer
 *
 * Prints key=value lines. Exits 1 on any contract violation, unbalanced stream
 * start/stop or footprint growth above SWOOP_STRESS_MAX_GROWTH_KIB (default 2048)
 * after warm-up.
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 */
#include <libproc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "swoop.h"

#define MS 1000000ULL
#define SEC 1000000000ULL

static unsigned long failures = 0;
#define EXPECT(condition, ...)                                         \
    do {                                                               \
        if (!(condition)) {                                            \
            fprintf(stderr, "abi_stress:%d: ", __LINE__);              \
            fprintf(stderr, __VA_ARGS__);                              \
            fputc('\n', stderr);                                       \
            if (++failures > 20) exit(1);                              \
        }                                                              \
    } while (0)
#define OK(call) EXPECT((call) == SWOOP_OK, "%s failed", #call)

static uint64_t footprint(void) {
    struct rusage_info_v4 info;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&info) != 0) return 0;
    return info.ri_phys_footprint;
}

typedef struct {
    SwoopEngine *engine;
    uint64_t session, target, revision, sequence, now;
    uint32_t width, height;
    long starts, stops, streaming;
    unsigned long frames, observations, regions_max, deferred, unchanged, errors;
} Harness;

static void count(Harness *h, const SwoopCaptureUpdate *update) {
    switch (update->command) {
    case SWOOP_CAPTURE_START:
        EXPECT(!h->streaming, "start while streaming");
        h->starts++, h->streaming = 1;
        break;
    case SWOOP_CAPTURE_STOP:
        EXPECT(h->streaming, "stop while stopped");
        h->stops++, h->streaming = 0;
        break;
    case SWOOP_CAPTURE_RESTART:
        EXPECT(h->streaming, "restart while stopped");
        h->starts++, h->stops++;
        break;
    default:
        break;
    }
}

static SwoopTransform transform(uint32_t width, uint32_t height) {
    SwoopTransform t;
    memset(&t, 0, sizeof t);
    t.image_width = width;
    t.image_height = height;
    t.content.width = width;
    t.content.height = height;
    t.window_width = width / 2.0;
    t.window_height = height / 2.0;
    t.window_origin_x = -1440.0; /* a display left of the primary */
    t.window_origin_y = 120.0;
    return t;
}

static void begin(Harness *h, uint64_t session) {
    SwoopCapabilities caps;
    SwoopCaptureUpdate update;
    for (int i = 0; i < SWOOP_CAPABILITY_SLOTS; i++) caps.status[i] = SWOOP_CAPABILITY_UNSUPPORTED;
    caps.status[SWOOP_CAP_TARGET_SELECTION] = SWOOP_CAPABILITY_AVAILABLE;
    caps.status[SWOOP_CAP_VISUAL_CAPTURE] = SWOOP_CAPABILITY_AVAILABLE;
    OK(swoop_engine_set_capabilities(h->engine, &caps, h->now, &update));
    count(h, &update);
    SwoopScope scope;
    memset(&scope, 0, sizeof scope);
    h->session = session;
    h->target = 1;
    h->revision = 1;
    h->width = 1600;
    h->height = 1000;
    scope.session_id = h->session;
    scope.target_id = h->target;
    scope.geometry_revision = h->revision;
    scope.transform = transform(h->width, h->height);
    OK(swoop_engine_begin_scope(h->engine, &scope, h->now, &update));
    count(h, &update);
}

static void acquire(Harness *h, uint32_t consumer) {
    SwoopCaptureUpdate update;
    OK(swoop_engine_acquire_capture(h->engine, consumer, h->now, &update));
    count(h, &update);
}

static void release(Harness *h, uint32_t consumer, uint64_t *deadline) {
    SwoopCaptureUpdate update;
    OK(swoop_engine_release_capture(h->engine, consumer, h->now, &update));
    count(h, &update);
    if (deadline && update.next_deadline_ns != SWOOP_NO_DEADLINE) *deadline = update.next_deadline_ns;
}

static void poll_until_stopped(Harness *h, uint64_t deadline) {
    SwoopCaptureUpdate update;
    h->now = deadline;
    OK(swoop_engine_poll(h->engine, h->now, &update));
    count(h, &update);
    EXPECT(!h->streaming, "stream still running after the release grace deadline");
}

static void end(Harness *h, uint32_t reason) {
    SwoopCaptureUpdate update;
    OK(swoop_engine_end_scope(h->engine, reason, h->now, &update));
    count(h, &update);
    EXPECT(!h->streaming, "stream still running after the scope ended");
}

/* Submits one frame. `kind`: 0 idle, 1 small damage, 2 large damage, 3 full. */
static void frame(Harness *h, int kind, uint32_t salt) {
    if (!h->streaming) return; /* the native adapter never delivers when stopped */
    SwoopFrame f;
    memset(&f, 0, sizeof f);
    f.sequence = ++h->sequence;
    f.capture_time_ns = h->now;
    f.session_id = h->session;
    f.target_id = h->target;
    f.geometry_revision = h->revision;
    f.pixel_width = h->width;
    f.pixel_height = h->height;
    f.status = kind == 0 ? SWOOP_FRAME_IDLE : SWOOP_FRAME_COMPLETE;
    f.damage_kind = kind == 3 ? SWOOP_DAMAGE_FULL : SWOOP_DAMAGE_KNOWN;
    SwoopPixelRect damage[3];
    size_t n = 0;
    if (kind == 1) {
        damage[n++] = (SwoopPixelRect){(int32_t)(100 + (salt % 40) * 12), 200, 24, 32};
        damage[n++] = (SwoopPixelRect){(int32_t)(salt % 1500), (int32_t)(salt % 900), 8, 8};
    } else if (kind == 2) {
        damage[n++] = (SwoopPixelRect){0, 200, h->width, h->height * 6 / 10};
    }
    SwoopFrameDecision decision;
    OK(swoop_engine_submit_frame(h->engine, &f, n ? damage : NULL, n, &decision));
    EXPECT(decision.disposition >= SWOOP_DISPOSITION_ACCEPTED && decision.disposition <= SWOOP_DISPOSITION_STALE,
           "unknown disposition %u", decision.disposition);
    EXPECT(decision.disposition != SWOOP_DISPOSITION_STALE, "current frame judged stale");
    h->frames++;
}

static void take(Harness *h, uint32_t consumer) {
    SwoopObservation observation;
    SwoopPixelRect regions[SWOOP_MAX_REGIONS];
    SwoopStatus status = swoop_engine_take_observation(h->engine, consumer, h->now, &observation, regions,
                                                       SWOOP_MAX_REGIONS);
    if (status != SWOOP_OK) {
        h->errors++;
        EXPECT(0, "take failed with status %d", status);
        return;
    }
    EXPECT(observation.region_count <= SWOOP_MAX_REGIONS, "region count %u", observation.region_count);
    if (observation.region_count > h->regions_max) h->regions_max = observation.region_count;
    EXPECT(observation.kind != SWOOP_OBSERVATION_BUSY, "busy although every ticket was acknowledged");
    if (observation.kind == SWOOP_OBSERVATION_DEFERRED) h->deferred++;
    if (observation.kind == SWOOP_OBSERVATION_UNCHANGED) h->unchanged++;
    if (observation.kind == SWOOP_OBSERVATION_REGIONS || observation.kind == SWOOP_OBSERVATION_FULL) {
        EXPECT(observation.ticket != 0, "zero ticket");
        for (uint32_t i = 0; i < observation.region_count; i++) {
            EXPECT(regions[i].x >= 0 && regions[i].y >= 0 && regions[i].x + regions[i].width <= h->width &&
                       regions[i].y + regions[i].height <= h->height,
                   "region outside the image");
        }
        uint32_t result = 0;
        OK(swoop_engine_acknowledge(h->engine, consumer, observation.ticket, SWOOP_CONSUME_PROCESSED, &result));
        EXPECT(result == SWOOP_ACK_ACCEPTED, "ack result %u", result);
        /* A ticket is single-use. */
        OK(swoop_engine_acknowledge(h->engine, consumer, observation.ticket, SWOOP_CONSUME_PROCESSED, &result));
        EXPECT(result == SWOOP_ACK_IGNORED, "reused ticket accepted (%u)", result);
        h->observations++;
    }
}

static void resize(Harness *h, uint32_t width, uint32_t height) {
    h->revision++;
    h->width = width;
    h->height = height;
    SwoopTransform t = transform(width, height);
    OK(swoop_engine_update_geometry(h->engine, h->revision, &t, h->now));
}

static void report_memory(const char *prefix, uint64_t baseline, uint64_t peak, uint64_t last) {
    long limit_kib = getenv("SWOOP_STRESS_MAX_GROWTH_KIB") ? atol(getenv("SWOOP_STRESS_MAX_GROWTH_KIB")) : 2048;
    long growth_kib = ((long)last - (long)baseline) / 1024;
    printf("%s_footprint_after_warmup_bytes=%llu\n", prefix, (unsigned long long)baseline);
    printf("%s_footprint_peak_bytes=%llu\n", prefix, (unsigned long long)peak);
    printf("%s_footprint_end_bytes=%llu\n", prefix, (unsigned long long)last);
    printf("%s_footprint_growth_kib=%ld\n", prefix, growth_kib);
    EXPECT(growth_kib <= limit_kib, "%s footprint grew %ld KiB after warm-up (limit %ld)", prefix, growth_kib,
           limit_kib);
}

static int cycles(long n) {
    Harness h;
    memset(&h, 0, sizeof h);
    SwoopEngine *persistent = NULL;
    uint64_t persistent_now = 0; /* time never decreases on one engine */
    OK(swoop_engine_create(NULL, &persistent));
    uint64_t baseline = 0, peak = 0, last = 0;
    long warmup = n / 10 > 0 ? n / 10 : 1;
    for (long i = 0; i < n; i++) {
        int fresh = i % 2 == 0;
        if (fresh) {
            h.engine = NULL;
            OK(swoop_engine_create(NULL, &h.engine));
            h.now = 0;
        } else {
            h.engine = persistent;
            h.now = persistent_now;
        }
        begin(&h, (uint64_t)i + 1);
        acquire(&h, SWOOP_CONSUMER_VERIFIER);
        acquire(&h, SWOOP_CONSUMER_MODEL);
        EXPECT(h.streaming, "no stream after acquire (cycle %ld)", i);
        h.now += 10 * MS;
        frame(&h, 3, 0);
        take(&h, SWOOP_CONSUMER_VERIFIER);
        take(&h, SWOOP_CONSUMER_MODEL);
        for (uint32_t k = 0; k < 60; k++) {
            h.now += 16 * MS;
            frame(&h, k % 10 == 9 ? 2 : (k % 3 ? 0 : 1), k + (uint32_t)i);
            take(&h, SWOOP_CONSUMER_VERIFIER);
            if (k % 20 == 19) take(&h, SWOOP_CONSUMER_MODEL);
        }
        if (i % 3 == 0) {
            /* Session ends while capturing: the stream stops immediately. */
            end(&h, i % 2 ? SWOOP_END_USER_STOP : SWOOP_END_SCREEN_LOCKED);
        } else {
            uint64_t deadline = 0;
            h.now += MS;
            release(&h, SWOOP_CONSUMER_VERIFIER, NULL);
            release(&h, SWOOP_CONSUMER_MODEL, &deadline);
            EXPECT(deadline != 0, "no release deadline");
            poll_until_stopped(&h, deadline);
            end(&h, SWOOP_END_USER_STOP);
        }
        EXPECT(h.starts == h.stops, "unbalanced stream after cycle %ld: %ld starts, %ld stops", i, h.starts, h.stops);
        if (fresh) swoop_engine_destroy(h.engine);
        else persistent_now = h.now + SEC;
        last = footprint();
        if (i + 1 == warmup) baseline = last;
        if (i + 1 >= warmup && last > peak) peak = last;
    }
    swoop_engine_destroy(persistent);
    printf("cycles=%ld\ncycles_stream_starts=%ld\ncycles_stream_stops=%ld\ncycles_frames=%lu\n", n, h.starts, h.stops,
           h.frames);
    printf("cycles_observations=%lu\ncycles_max_regions=%lu\n", h.observations, h.regions_max);
    report_memory("cycles", baseline, peak, last);
    printf("cycles_result=%s\n", failures ? "fail" : "pass");
    return failures ? 1 : 0;
}

static int session(long seconds, long fps) {
    Harness h;
    memset(&h, 0, sizeof h);
    OK(swoop_engine_create(NULL, &h.engine));
    begin(&h, 1);
    acquire(&h, SWOOP_CONSUMER_VERIFIER);
    acquire(&h, SWOOP_CONSUMER_MODEL);
    uint64_t interval = SEC / (uint64_t)fps;
    uint64_t baseline = 0, peak = 0, last = 0;
    long warmup = seconds / 10 > 60 ? 60 : (seconds / 10 > 0 ? seconds / 10 : 1);
    int resized = 0;
    for (long s = 0; s < seconds; s++) {
        int phase = (int)((s / 30) % 5); /* typing, scrolling, static, spinner, idle release */
        if (s > 0 && s % 300 == 0) {
            resized = !resized;
            resize(&h, resized ? 1200 : 1600, resized ? 800 : 1000);
        }
        if (phase == 4 && s % 30 == 0) {
            /* Every consumer leaves for 2 s, so the stream stops and restarts. */
            uint64_t deadline = 0;
            release(&h, SWOOP_CONSUMER_VERIFIER, NULL);
            release(&h, SWOOP_CONSUMER_MODEL, &deadline);
            poll_until_stopped(&h, deadline);
            h.now += 1500 * MS; /* 2 s after the release */
            acquire(&h, SWOOP_CONSUMER_VERIFIER);
            acquire(&h, SWOOP_CONSUMER_MODEL);
            EXPECT(h.streaming, "stream did not restart");
        }
        for (long f = 0; f < fps; f++) {
            h.now += interval;
            uint32_t salt = (uint32_t)(s * fps + f);
            int kind;
            switch (phase) {
            case 0: kind = f % 4 == 0 ? 1 : 0; break;                   /* typing */
            case 1: kind = 2; break;                                     /* scrolling */
            case 2: kind = 0; break;                                     /* static */
            case 3: kind = 1; break;                                     /* spinner */
            default: kind = f == 0 ? 3 : (f % 8 == 0 ? 1 : 0); break;    /* after restart */
            }
            frame(&h, kind, salt);
            if (phase != 1 || f % 4 == 0) take(&h, SWOOP_CONSUMER_VERIFIER); /* verifier lags while scrolling */
        }
        take(&h, SWOOP_CONSUMER_MODEL); /* slow consumer: once per second */
        if (s % 60 == 59 || s == seconds - 1) {
            last = footprint();
            if (s + 1 >= warmup && baseline == 0) baseline = last;
            if (baseline && last > peak) peak = last;
        }
    }
    end(&h, SWOOP_END_USER_STOP);
    EXPECT(h.starts == h.stops, "unbalanced stream: %ld starts, %ld stops", h.starts, h.stops);
    SwoopObservationStats stats;
    OK(swoop_engine_stats(h.engine, &stats));
    swoop_engine_destroy(h.engine);
    printf("session_virtual_seconds=%ld\nsession_fps=%ld\nsession_frames=%lu\n", seconds, fps, h.frames);
    printf("session_stream_starts=%ld\nsession_stream_stops=%ld\nsession_geometry_revisions=%llu\n", h.starts, h.stops,
           (unsigned long long)h.revision);
    printf("session_observations=%lu\nsession_unchanged=%lu\nsession_deferred=%lu\nsession_max_regions=%lu\n",
           h.observations, h.unchanged, h.deferred, h.regions_max);
    printf("session_engine_delivered=%llu\nsession_engine_ignored_acks=%llu\n",
           (unsigned long long)stats.observations_delivered, (unsigned long long)stats.acknowledgements_ignored);
    report_memory("session", baseline, peak, last);
    printf("session_result=%s\n", failures ? "fail" : "pass");
    return failures ? 1 : 0;
}

int main(int argc, char **argv) {
    if (swoop_abi_version() != SWOOP_ABI_VERSION) {
        fprintf(stderr, "abi_stress: header and library ABI versions differ\n");
        return 1;
    }
    if (argc == 3 && strcmp(argv[1], "cycles") == 0) return cycles(atol(argv[2]));
    if (argc == 4 && strcmp(argv[1], "session") == 0) return session(atol(argv[2]), atol(argv[3]));
    fprintf(stderr, "usage: abi_stress cycles <n> | abi_stress session <seconds> <fps>\n");
    return 2;
}

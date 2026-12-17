/*
 * Compiles include/swoop.h with a C compiler, links the static library and
 * checks that C and Rust agree on layout and basic behavior.
 * Run with `make test-abi`.
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 */
#include <stdalign.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "swoop.h"

#define CHECK(condition)                                                          \
    do {                                                                          \
        if (!(condition)) {                                                       \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            exit(1);                                                              \
        }                                                                         \
    } while (0)

#define CHECK_LAYOUT(tag, type, size, align)                 \
    do {                                                     \
        _Static_assert(sizeof(type) == (size), #type " size"); \
        _Static_assert(alignof(type) == (align), #type " align"); \
        CHECK(swoop_abi_struct_size(tag) == sizeof(type));   \
        CHECK(swoop_abi_struct_align(tag) == alignof(type)); \
    } while (0)

int main(void) {
    CHECK(swoop_abi_version() == SWOOP_ABI_VERSION);

    CHECK_LAYOUT(SWOOP_STRUCT_PIXEL_RECT, SwoopPixelRect, 16, 4);
    CHECK_LAYOUT(SWOOP_STRUCT_POINT_RECT, SwoopPointRect, 32, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_TRANSFORM, SwoopTransform, 56, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_ENGINE_CONFIG, SwoopEngineConfig, 32, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_CAPABILITIES, SwoopCapabilities, 16, 1);
    CHECK_LAYOUT(SWOOP_STRUCT_SCOPE, SwoopScope, 80, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_FRAME, SwoopFrame, 56, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_FRAME_DECISION, SwoopFrameDecision, 24, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_OBSERVATION, SwoopObservation, 48, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_CAPTURE_UPDATE, SwoopCaptureUpdate, 16, 8);
    CHECK_LAYOUT(SWOOP_STRUCT_STATS, SwoopObservationStats, 64, 8);
    CHECK(offsetof(SwoopTransform, content) == 8);
    CHECK(offsetof(SwoopScope, transform) == 24);
    CHECK(offsetof(SwoopFrame, status) == 48);
    CHECK(offsetof(SwoopObservation, kind) == 32);
    CHECK(swoop_abi_struct_size(0) == 0);
    CHECK(swoop_abi_struct_size(12345) == 0);

    /* Repeated create and destroy. */
    for (int i = 0; i < 1000; i++) {
        SwoopEngine *engine = NULL;
        CHECK(swoop_engine_create(NULL, &engine) == SWOOP_OK);
        CHECK(engine != NULL);
        swoop_engine_destroy(engine);
    }
    swoop_engine_destroy(NULL);

    /* Version mismatch is rejected. */
    SwoopEngineConfig config = {0};
    config.abi_version = SWOOP_ABI_VERSION + 1;
    config.struct_size = sizeof(SwoopEngineConfig);
    SwoopEngine *engine = (SwoopEngine *)0x1;
    CHECK(swoop_engine_create(&config, &engine) == SWOOP_ERR_ABI_MISMATCH);
    CHECK(engine == NULL);
    config.abi_version = SWOOP_ABI_VERSION;
    CHECK(swoop_engine_create(&config, &engine) == SWOOP_OK);

    /* A minimal scoped observation. */
    SwoopCaptureUpdate update;
    SwoopCapabilities caps;
    for (int i = 0; i < SWOOP_CAPABILITY_SLOTS; i++) caps.status[i] = SWOOP_CAPABILITY_UNSUPPORTED;
    caps.status[SWOOP_CAP_TARGET_SELECTION] = SWOOP_CAPABILITY_AVAILABLE;
    caps.status[SWOOP_CAP_VISUAL_CAPTURE] = SWOOP_CAPABILITY_AVAILABLE;
    CHECK(swoop_engine_set_capabilities(engine, &caps, 0, &update) == SWOOP_OK);

    SwoopScope scope = {0};
    scope.session_id = 1;
    scope.target_id = 2;
    scope.geometry_revision = 1;
    scope.transform.image_width = 800;
    scope.transform.image_height = 600;
    scope.transform.content.width = 800;
    scope.transform.content.height = 600;
    scope.transform.window_width = 400.0;
    scope.transform.window_height = 300.0;
    scope.transform.window_origin_x = -1920.0;
    CHECK(swoop_engine_begin_scope(engine, &scope, 0, &update) == SWOOP_OK);
    CHECK(swoop_engine_acquire_capture(engine, SWOOP_CONSUMER_VERIFIER, 0, &update) == SWOOP_OK);
    CHECK(update.command == SWOOP_CAPTURE_START);

    SwoopFrame frame = {0};
    frame.sequence = 1;
    frame.session_id = 1;
    frame.target_id = 2;
    frame.geometry_revision = 1;
    frame.pixel_width = 800;
    frame.pixel_height = 600;
    frame.status = SWOOP_FRAME_COMPLETE;
    frame.damage_kind = SWOOP_DAMAGE_FULL;
    SwoopFrameDecision decision;
    CHECK(swoop_engine_submit_frame(engine, &frame, NULL, 0, &decision) == SWOOP_OK);

    SwoopObservation observation;
    SwoopPixelRect regions[SWOOP_MAX_REGIONS];
    CHECK(swoop_engine_take_observation(engine, SWOOP_CONSUMER_VERIFIER, 1, &observation, regions,
                                        SWOOP_MAX_REGIONS) == SWOOP_OK);
    CHECK(observation.kind == SWOOP_OBSERVATION_FULL);
    CHECK(observation.full_reason == SWOOP_FULL_REASON_BASELINE);
    CHECK(observation.region_count == 1);
    CHECK(regions[0].width == 800 && regions[0].height == 600);
    uint32_t ack = 0;
    CHECK(swoop_engine_acknowledge(engine, SWOOP_CONSUMER_VERIFIER, observation.ticket,
                                   SWOOP_CONSUME_PROCESSED, &ack) == SWOOP_OK);
    CHECK(ack == SWOOP_ACK_ACCEPTED);

    /* Acquiring after the grace deadline expired restarts the stream. */
    const uint64_t grace = 500000000;
    CHECK(swoop_engine_release_capture(engine, SWOOP_CONSUMER_VERIFIER, 2, &update) == SWOOP_OK);
    CHECK(update.command == SWOOP_CAPTURE_NONE && update.next_deadline_ns == 2 + grace);
    CHECK(swoop_engine_acquire_capture(engine, SWOOP_CONSUMER_MODEL, 2 + grace, &update) == SWOOP_OK);
    CHECK(update.command == SWOOP_CAPTURE_RESTART && update.next_deadline_ns == SWOOP_NO_DEADLINE);

    CHECK(swoop_engine_end_scope(engine, SWOOP_END_SYSTEM_SLEEP, 2 + grace, &update) == SWOOP_OK);
    CHECK(update.command == SWOOP_CAPTURE_STOP);
    swoop_engine_destroy(engine);

    printf("swoop C ABI check passed (ABI version %u)\n", swoop_abi_version());
    return 0;
}

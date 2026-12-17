/*
 * Swoop core C ABI, version 4.
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 *
 * Rules
 * - One serialized caller per engine handle. The engine is not thread-safe.
 * - Times are unsigned 64-bit monotonic nanoseconds relative to session start
 *   and must never decrease between calls on the same engine.
 * - Input pointers are borrowed for the duration of the call only.
 * - Output pointers are caller-owned. Region buffers must hold at least
 *   SWOOP_MAX_REGIONS entries.
 * - Every function that can fail returns a SwoopStatus. On any error the
 *   caller must stop the affected work. Panics never unwind across the ABI;
 *   after SWOOP_ERR_PANIC the handle is poisoned and only destroy is valid.
 * - Tags and enumerations are fixed-width integers, never C enums.
 */
#ifndef SWOOP_H
#define SWOOP_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SWOOP_ABI_VERSION 4
#define SWOOP_MAX_REGIONS 16
#define SWOOP_MAX_DAMAGE_INPUT 4096
#define SWOOP_CAPABILITY_SLOTS 16
#define SWOOP_NO_DEADLINE UINT64_MAX

/* Status codes */
typedef int32_t SwoopStatus;
#define SWOOP_OK 0
#define SWOOP_ERR_NULL_POINTER -1
#define SWOOP_ERR_ABI_MISMATCH -2
#define SWOOP_ERR_INVALID_ARGUMENT -3
#define SWOOP_ERR_INVALID_STATE -4
#define SWOOP_ERR_STALE -5
#define SWOOP_ERR_CAPACITY -6
#define SWOOP_ERR_UNAVAILABLE -7
#define SWOOP_ERR_POISONED -8
#define SWOOP_ERR_PANIC -9

/* Struct tags for swoop_abi_struct_size / swoop_abi_struct_align */
#define SWOOP_STRUCT_PIXEL_RECT 1
#define SWOOP_STRUCT_POINT_RECT 2
#define SWOOP_STRUCT_TRANSFORM 3
#define SWOOP_STRUCT_ENGINE_CONFIG 4
#define SWOOP_STRUCT_CAPABILITIES 5
#define SWOOP_STRUCT_SCOPE 6
#define SWOOP_STRUCT_FRAME 7
#define SWOOP_STRUCT_FRAME_DECISION 8
#define SWOOP_STRUCT_OBSERVATION 9
#define SWOOP_STRUCT_CAPTURE_UPDATE 10
#define SWOOP_STRUCT_STATS 11

/* Capability statuses (one uint8_t per slot) */
#define SWOOP_CAPABILITY_AVAILABLE 0
#define SWOOP_CAPABILITY_PERMISSION_REQUIRED 1
#define SWOOP_CAPABILITY_DENIED 2
#define SWOOP_CAPABILITY_UNSUPPORTED 3
#define SWOOP_CAPABILITY_TEMPORARILY_UNAVAILABLE 4

/* Capability slots */
#define SWOOP_CAP_TARGET_SELECTION 0
#define SWOOP_CAP_SEMANTIC_ACCESS 1
#define SWOOP_CAP_VISUAL_CAPTURE 2
#define SWOOP_CAP_OVERLAY_POSITIONING 3
#define SWOOP_CAP_FOCUS_TRACKING 4
#define SWOOP_CAP_TARGET_VERIFICATION 5
#define SWOOP_CAP_TAKEOVER_DETECTION 6
#define SWOOP_CAP_NATIVE_EFFECTS 7
#define SWOOP_CAP_LOCAL_TRANSCRIPTION 8
#define SWOOP_CAP_TALK_SHORTCUT 9
#define SWOOP_CAP_CREDENTIAL_STORAGE 10

/* Frame status */
#define SWOOP_FRAME_COMPLETE 1
#define SWOOP_FRAME_IDLE 2
#define SWOOP_FRAME_BLANK 3
#define SWOOP_FRAME_SUSPENDED 4
#define SWOOP_FRAME_STARTED 5
#define SWOOP_FRAME_STOPPED 6

/* Damage kind */
#define SWOOP_DAMAGE_KNOWN 1
#define SWOOP_DAMAGE_UNKNOWN 2
#define SWOOP_DAMAGE_FULL 3

/* Frame disposition */
#define SWOOP_DISPOSITION_ACCEPTED 1
#define SWOOP_DISPOSITION_UNCHANGED 2
#define SWOOP_DISPOSITION_IDLE 3
#define SWOOP_DISPOSITION_DISCONTINUITY 4
#define SWOOP_DISPOSITION_STALE 5

/* Frame decision flags */
#define SWOOP_FRAME_FLAG_FULL_REFRESH_REQUIRED 1
#define SWOOP_FRAME_FLAG_UNKNOWN_DAMAGE 2
#define SWOOP_FRAME_FLAG_SEQUENCE_GAP 4
#define SWOOP_FRAME_FLAG_CONSERVATIVE_FULL 8
#define SWOOP_FRAME_FLAG_GEOMETRY_MISMATCH 16

/* Motion */
#define SWOOP_MOTION_STILL 0
#define SWOOP_MOTION_MOVING 1

/* Consumers */
#define SWOOP_CONSUMER_VERIFIER 0
#define SWOOP_CONSUMER_MODEL 1

/* Observation kinds */
#define SWOOP_OBSERVATION_NOTHING_AVAILABLE 0
#define SWOOP_OBSERVATION_UNCHANGED 1
#define SWOOP_OBSERVATION_REGIONS 2
#define SWOOP_OBSERVATION_FULL 3
#define SWOOP_OBSERVATION_BUSY 4
#define SWOOP_OBSERVATION_DEFERRED 5
#define SWOOP_OBSERVATION_DETACHED 6

/* Full observation reasons */
#define SWOOP_FULL_REASON_NONE 0
#define SWOOP_FULL_REASON_BASELINE 1
#define SWOOP_FULL_REASON_MANY_CHANGES 2
#define SWOOP_FULL_REASON_UNKNOWN_DAMAGE 3
#define SWOOP_FULL_REASON_DISCONTINUITY 4
#define SWOOP_FULL_REASON_GEOMETRY_CHANGED 5

/* Consume outcomes and acknowledgement results */
#define SWOOP_CONSUME_PROCESSED 1
#define SWOOP_CONSUME_FAILED 2
#define SWOOP_ACK_ACCEPTED 1
#define SWOOP_ACK_REQUEUED 2
#define SWOOP_ACK_IGNORED 3

/* Capture commands */
#define SWOOP_CAPTURE_NONE 0
#define SWOOP_CAPTURE_START 1
#define SWOOP_CAPTURE_STOP 2
/* The release grace period expired before this acquire was processed: stop
 * the old stream and release its buffers, then start a fresh stream. */
#define SWOOP_CAPTURE_RESTART 3

/* Scope end reasons */
#define SWOOP_END_USER_STOP 1
#define SWOOP_END_TARGET_LOST 2
#define SWOOP_END_CAPTURE_LOST 3
#define SWOOP_END_PERMISSION_REVOKED 4
#define SWOOP_END_SCREEN_LOCKED 5   /* screen locked or login session inactive */
#define SWOOP_END_QUIT 6
#define SWOOP_END_TARGET_CHANGED 7
#define SWOOP_END_SYSTEM_SLEEP 8

typedef struct SwoopEngine SwoopEngine;

/* Integer rectangle in capture pixels, top-left origin. */
typedef struct SwoopPixelRect {
    int32_t x;
    int32_t y;
    uint32_t width;
    uint32_t height;
} SwoopPixelRect;

/* Rectangle in logical points. */
typedef struct SwoopPointRect {
    double x;
    double y;
    double width;
    double height;
} SwoopPointRect;

/* Mapping between a delivered image and the selected window. */
typedef struct SwoopTransform {
    uint32_t image_width;
    uint32_t image_height;
    SwoopPixelRect content;   /* window content inside the image, in image pixels */
    double window_width;      /* logical points */
    double window_height;
    double window_origin_x;   /* global logical points, top-left origin, may be negative */
    double window_origin_y;
} SwoopTransform;

typedef struct SwoopEngineConfig {
    uint32_t abi_version;          /* must equal SWOOP_ABI_VERSION */
    uint32_t struct_size;          /* must equal sizeof(SwoopEngineConfig) */
    uint64_t release_grace_ns;     /* 0 selects the default (500 ms) */
    uint64_t motion_settle_ns;     /* 0 selects the default (100 ms) */
    uint64_t motion_reassess_ns;   /* 0 selects the default (500 ms) */
} SwoopEngineConfig;

typedef struct SwoopCapabilities {
    uint8_t status[SWOOP_CAPABILITY_SLOTS];
} SwoopCapabilities;

typedef struct SwoopScope {
    uint64_t session_id;           /* non-zero, adapter-chosen */
    uint64_t target_id;            /* non-zero, session-scoped, never a raw OS handle */
    uint64_t geometry_revision;
    SwoopTransform transform;
} SwoopScope;

typedef struct SwoopFrame {
    uint64_t sequence;             /* adapter-assigned, +1 per delivered sample */
    uint64_t capture_time_ns;
    uint64_t session_id;
    uint64_t target_id;
    uint64_t geometry_revision;
    uint32_t pixel_width;
    uint32_t pixel_height;
    uint32_t status;               /* SWOOP_FRAME_* */
    uint32_t damage_kind;          /* SWOOP_DAMAGE_* */
} SwoopFrame;

typedef struct SwoopFrameDecision {
    uint32_t disposition;          /* SWOOP_DISPOSITION_* */
    uint32_t motion;               /* SWOOP_MOTION_* */
    uint32_t changed_regions;
    uint32_t flags;                /* SWOOP_FRAME_FLAG_* */
    uint64_t changed_area_px;
} SwoopFrameDecision;

typedef struct SwoopObservation {
    uint64_t ticket;               /* non-zero for REGIONS and FULL */
    uint64_t frame_sequence;
    uint64_t frame_time_ns;
    uint64_t retry_at_ns;          /* SWOOP_NO_DEADLINE unless DEFERRED */
    uint32_t kind;                 /* SWOOP_OBSERVATION_* */
    uint32_t full_reason;          /* SWOOP_FULL_REASON_* */
    uint32_t region_count;
    uint32_t reserved;
} SwoopObservation;

typedef struct SwoopCaptureUpdate {
    uint32_t command;              /* SWOOP_CAPTURE_* */
    uint32_t reserved;
    uint64_t next_deadline_ns;     /* SWOOP_NO_DEADLINE if none */
} SwoopCaptureUpdate;

typedef struct SwoopObservationStats {
    uint64_t frames_complete;
    uint64_t frames_idle;
    uint64_t frames_stale;
    uint64_t discontinuities;
    uint64_t observations_delivered;
    uint64_t observations_unchanged;
    uint64_t observations_deferred;
    uint64_t acknowledgements_ignored;
} SwoopObservationStats;

/* ABI introspection */
uint32_t swoop_abi_version(void);
/* Returns 0 for an unknown tag. */
size_t swoop_abi_struct_size(uint32_t struct_tag);
size_t swoop_abi_struct_align(uint32_t struct_tag);

/* Lifecycle. `config` may be NULL for defaults. */
SwoopStatus swoop_engine_create(const SwoopEngineConfig *config, SwoopEngine **out_engine);
/* Accepts NULL. The handle must not be used afterwards. */
void swoop_engine_destroy(SwoopEngine *engine);

/* Losing target selection ends the scope even when capture is idle. */
SwoopStatus swoop_engine_set_capabilities(SwoopEngine *engine,
                                          const SwoopCapabilities *capabilities,
                                          uint64_t now_ns,
                                          SwoopCaptureUpdate *out_update);

/* Scope */
SwoopStatus swoop_engine_begin_scope(SwoopEngine *engine, const SwoopScope *scope,
                                     uint64_t now_ns, SwoopCaptureUpdate *out_update);
SwoopStatus swoop_engine_update_geometry(SwoopEngine *engine, uint64_t geometry_revision,
                                         const SwoopTransform *transform, uint64_t now_ns);
SwoopStatus swoop_engine_end_scope(SwoopEngine *engine, uint32_t reason, uint64_t now_ns,
                                   SwoopCaptureUpdate *out_update);

/* Capture lifecycle */
SwoopStatus swoop_engine_acquire_capture(SwoopEngine *engine, uint32_t consumer,
                                         uint64_t now_ns, SwoopCaptureUpdate *out_update);
SwoopStatus swoop_engine_release_capture(SwoopEngine *engine, uint32_t consumer,
                                         uint64_t now_ns, SwoopCaptureUpdate *out_update);
SwoopStatus swoop_engine_poll(SwoopEngine *engine, uint64_t now_ns,
                              SwoopCaptureUpdate *out_update);

/* Observation. `damage` may be NULL when `damage_count` is 0. */
SwoopStatus swoop_engine_submit_frame(SwoopEngine *engine, const SwoopFrame *frame,
                                      const SwoopPixelRect *damage, size_t damage_count,
                                      SwoopFrameDecision *out_decision);
/* `regions` must hold at least SWOOP_MAX_REGIONS entries. */
SwoopStatus swoop_engine_take_observation(SwoopEngine *engine, uint32_t consumer,
                                          uint64_t now_ns, SwoopObservation *out_observation,
                                          SwoopPixelRect *regions, size_t region_capacity);
SwoopStatus swoop_engine_acknowledge(SwoopEngine *engine, uint32_t consumer, uint64_t ticket,
                                     uint32_t outcome, uint32_t *out_result);
SwoopStatus swoop_engine_stats(const SwoopEngine *engine, SwoopObservationStats *out_stats);

/* Geometry */
SwoopStatus swoop_engine_map_pixel_rect(const SwoopEngine *engine, uint64_t geometry_revision,
                                        const SwoopPixelRect *rect,
                                        SwoopPointRect *out_window_rect);
SwoopStatus swoop_recommended_capture_size(double window_width, double window_height,
                                           double scale, uint32_t max_long_edge,
                                           uint32_t *out_width, uint32_t *out_height);

#ifdef __cplusplus
}
#endif

#endif /* SWOOP_H */

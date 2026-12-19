/*
 * Swoop command decisions C ABI, version 9.
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 *
 * Self-contained: this header does not require swoop.h and can be included
 * before, after or without it. Names use the SwoopCommand / SWOOP_CMD_ /
 * swoop_commands_ prefixes so nothing collides with the observation ABI.
 *
 * Rules
 * - One serialized caller per handle (on macOS, one Swift actor).
 * - Times are uint64 monotonic nanoseconds relative to session start and
 *   must never decrease between calls on the same handle (except stop).
 * - Input pointers are borrowed for the duration of the call only. Strings
 *   are UTF-8 byte ranges with explicit lengths, never NUL-terminated.
 * - Every call returns a SwoopCommandStatus. On SWOOP_CMD_OK the decision is
 *   written to `out`; on error `out` is untouched and the caller must stop the
 *   affected work. Structural errors (null pointers, unknown tags or bits,
 *   bad ranges, invalid UTF-8) are rejected before the engine sees them.
 *   Data the engine rejects for the outstanding request (for example facts
 *   carrying a secure field's value) also cancels that task.
 * - Panics never unwind across the ABI. After SWOOP_CMD_ERR_PANIC the handle
 *   is poisoned and only destroy is valid.
 * - Tags are fixed-width integers, never C enums. Unknown tags, flag bits
 *   and non-zero reserved fields are rejected.
 *
 * Driving the engine
 * Every call returns one SwoopCommandDecision. Perform its `effect` (at most
 * one), honor its `cleanup` bits, and call swoop_commands_poll at
 * `deadline_ns` if it is not SWOOP_CMD_NO_DEADLINE. Report results with the
 * IDs and generation the decision carried. A result with an old ID or
 * generation returns effect NONE with reason STALE_RESULT_IGNORED and never
 * acts. Only effect PERFORM authorizes a native primitive.
 */
#ifndef SWOOP_COMMANDS_H
#define SWOOP_COMMANDS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SWOOP_COMMANDS_ABI_VERSION 11
#define SWOOP_CMD_NO_DEADLINE UINT64_MAX
#define SWOOP_CMD_NO_CAPABILITY UINT32_MAX
#define SWOOP_CMD_CAPABILITY_SLOTS 16
#define SWOOP_CMD_MAX_ELEMENTS 200
#define SWOOP_CMD_MAX_LABEL_BYTES 512
#define SWOOP_CMD_MAX_LITERAL_BYTES 4096
#define SWOOP_CMD_MAX_VALUE_BYTES 65536
#define SWOOP_CMD_MAX_EXPLANATION_BYTES 500
#define SWOOP_CMD_MAX_INPUT_BYTES 1048576

/* Status codes (same values as SwoopStatus in swoop.h) */
typedef int32_t SwoopCommandStatus;
#define SWOOP_CMD_OK 0
#define SWOOP_CMD_ERR_NULL_POINTER -1
#define SWOOP_CMD_ERR_ABI_MISMATCH -2
#define SWOOP_CMD_ERR_INVALID_ARGUMENT -3
#define SWOOP_CMD_ERR_INVALID_STATE -4
#define SWOOP_CMD_ERR_STALE -5      /* copy helpers: the ID is no longer current */
#define SWOOP_CMD_ERR_CAPACITY -6
#define SWOOP_CMD_ERR_POISONED -8
#define SWOOP_CMD_ERR_PANIC -9

/* Struct tags for swoop_commands_struct_size / swoop_commands_struct_align */
#define SWOOP_CMD_STRUCT_CONFIG 1
#define SWOOP_CMD_STRUCT_RECT 2
#define SWOOP_CMD_STRUCT_DECISION 3
#define SWOOP_CMD_STRUCT_ELEMENT 4
#define SWOOP_CMD_STRUCT_SNAPSHOT 5
#define SWOOP_CMD_STRUCT_FACTS 6
#define SWOOP_CMD_STRUCT_PROPOSAL 7
#define SWOOP_CMD_STRUCT_REMOTE_SELECTION 8
#define SWOOP_CMD_STRUCT_IMAGE 9

/* Capability slots (same indices as SWOOP_CAP_* in swoop.h). Each slot holds
 * 0 available, 1 permission required, 2 denied, 3 unsupported,
 * 4 temporarily unavailable. Slots 11-15 must be 3. */
#define SWOOP_CMD_CAP_TARGET_SELECTION 0
#define SWOOP_CMD_CAP_SEMANTIC_ACCESS 1
#define SWOOP_CMD_CAP_VISUAL_CAPTURE 2
#define SWOOP_CMD_CAP_OVERLAY_POSITIONING 3
#define SWOOP_CMD_CAP_FOCUS_TRACKING 4
#define SWOOP_CMD_CAP_TARGET_VERIFICATION 5
#define SWOOP_CMD_CAP_TAKEOVER_DETECTION 6
#define SWOOP_CMD_CAP_NATIVE_EFFECTS 7
#define SWOOP_CMD_CAP_LOCAL_TRANSCRIPTION 8
#define SWOOP_CMD_CAP_TALK_SHORTCUT 9
#define SWOOP_CMD_CAP_CREDENTIAL_STORAGE 10

/* Session state */
#define SWOOP_CMD_STATE_INACTIVE 0
#define SWOOP_CMD_STATE_READY 1
#define SWOOP_CMD_STATE_LISTENING 2
#define SWOOP_CMD_STATE_RESOLVING 3
#define SWOOP_CMD_STATE_AWAITING_APPROVAL 4
#define SWOOP_CMD_STATE_EXECUTING 5
#define SWOOP_CMD_STATE_VERIFYING 6
#define SWOOP_CMD_STATE_INTERRUPTED 7

/* Mode */
#define SWOOP_CMD_MODE_GUIDE 1
#define SWOOP_CMD_MODE_ACT 2

/* Effects: what the adapter must do next (at most one per decision) */
#define SWOOP_CMD_EFFECT_NONE 0
#define SWOOP_CMD_EFFECT_QUERY_ELEMENTS 1    /* -> swoop_commands_submit_elements(request_id) */
#define SWOOP_CMD_EFFECT_HIGHLIGHT 2         /* show element_id at bounds; never input */
#define SWOOP_CMD_EFFECT_CLARIFY 3           /* ask; candidates via copy_candidates */
#define SWOOP_CMD_EFFECT_EXPLAIN 4           /* explain `reason`; nothing sent or dispatched */
#define SWOOP_CMD_EFFECT_READ_FACTS 5        /* -> swoop_commands_submit_facts(request_id) */
#define SWOOP_CMD_EFFECT_REQUEST_APPROVAL 6  /* preview, then approve/reject(approval_id) */
#define SWOOP_CMD_EFFECT_PREPARE_DISPATCH 7  /* re-read facts -> swoop_commands_authorize_dispatch */
#define SWOOP_CMD_EFFECT_PERFORM 8           /* check native cancel flag, perform once, report */
#define SWOOP_CMD_EFFECT_VERIFY 9            /* gather evidence -> swoop_commands_submit_evidence */
#define SWOOP_CMD_EFFECT_PREPARE_PAYLOAD 10  /* build payload -> swoop_commands_payload_ready */
#define SWOOP_CMD_EFFECT_TRANSMIT 11         /* send exactly the prepared payload */
#define SWOOP_CMD_EFFECT_COMPLETE 12         /* task finished; see reason */
#define SWOOP_CMD_EFFECT_INTERRUPTED 13      /* see RESUMABLE / UNCERTAIN_EFFECT flags */
#define SWOOP_CMD_EFFECT_ENDED 14            /* session ended; release everything */

/* Reasons */
#define SWOOP_CMD_REASON_NONE 0
#define SWOOP_CMD_REASON_LOCATED 1
#define SWOOP_CMD_REASON_GUIDE_ONLY 2
#define SWOOP_CMD_REASON_ACTION_UNSUPPORTED 3
#define SWOOP_CMD_REASON_AMBIGUOUS 4
#define SWOOP_CMD_REASON_NOT_FOUND 5
#define SWOOP_CMD_REASON_INCOMPLETE_ENUMERATION 6 /* CLARIFY, or a Guide-only HIGHLIGHT of the one search field seen */
#define SWOOP_CMD_REASON_TARGET_UNAVAILABLE 7
#define SWOOP_CMD_REASON_SECURE_FIELD 8
#define SWOOP_CMD_REASON_NO_FOCUSED_FIELD 9
#define SWOOP_CMD_REASON_EMPTY_REQUEST 10
#define SWOOP_CMD_REASON_UNRECOGNIZED 11
#define SWOOP_CMD_REASON_LITERAL_EMPTY 12
#define SWOOP_CMD_REASON_LITERAL_CONTROL_CHARACTER 13
#define SWOOP_CMD_REASON_LITERAL_LINE_BREAK 14
#define SWOOP_CMD_REASON_LITERAL_TOO_LONG 15
#define SWOOP_CMD_REASON_REQUEST_TOO_LONG 16
#define SWOOP_CMD_REASON_INVALID_LABEL 17
#define SWOOP_CMD_REASON_CONTROL_CHARACTER 18
#define SWOOP_CMD_REASON_MISSING_CAPABILITY 19  /* see `capability` */
#define SWOOP_CMD_REASON_ACT_UNAVAILABLE 20     /* see `capability` */
#define SWOOP_CMD_REASON_APPROVAL_REQUIRED 21
#define SWOOP_CMD_REASON_APPROVAL_REJECTED 22
#define SWOOP_CMD_REASON_APPROVAL_EXPIRED 23
#define SWOOP_CMD_REASON_VERIFIED 24
#define SWOOP_CMD_REASON_UNVERIFIED 25          /* "Couldn't verify" */
#define SWOOP_CMD_REASON_BOUNDARY 26
#define SWOOP_CMD_REASON_VERIFICATION_FAILED 27
#define SWOOP_CMD_REASON_TARGET_CHANGED 28
#define SWOOP_CMD_REASON_FOCUS_CHANGED 29
#define SWOOP_CMD_REASON_BLOCKED_BY_DIALOG 30
#define SWOOP_CMD_REASON_BUDGET_EXHAUSTED 31
#define SWOOP_CMD_REASON_EXECUTION_TIMEOUT 32
#define SWOOP_CMD_REASON_INTERRUPTED 33
#define SWOOP_CMD_REASON_RESUME_NOT_ALLOWED 34
#define SWOOP_CMD_REASON_IDLE_EXPIRED 35
#define SWOOP_CMD_REASON_STOPPED 36
#define SWOOP_CMD_REASON_TARGET_LOST 37
#define SWOOP_CMD_REASON_CAPTURE_REVOKED 38
#define SWOOP_CMD_REASON_CAPABILITY_LOST 39
#define SWOOP_CMD_REASON_STALE_RESULT_IGNORED 40
#define SWOOP_CMD_REASON_NATIVE_FAILED 41
#define SWOOP_CMD_REASON_PROPOSAL_REJECTED 42
#define SWOOP_CMD_REASON_PROPOSAL_REPEATED 43
#define SWOOP_CMD_REASON_REMOTE_UNAVAILABLE 44
#define SWOOP_CMD_REASON_MODEL_CLARIFY 45
#define SWOOP_CMD_REASON_MODEL_DONE 46
#define SWOOP_CMD_REASON_MODEL_UNSUPPORTED 47
#define SWOOP_CMD_REASON_PAYLOAD_CHANGED 48
#define SWOOP_CMD_REASON_PROVIDER_CHANGED 49
#define SWOOP_CMD_REASON_MODE_CHANGED 50
#define SWOOP_CMD_REASON_LISTENING_CANCELLED 51
#define SWOOP_CMD_REASON_VOICE_FAILED 52
#define SWOOP_CMD_REASON_STEP_VERIFIED 53
#define SWOOP_CMD_REASON_VISUAL_GUIDANCE 54
#define SWOOP_CMD_REASON_RESUMED 55
#define SWOOP_CMD_REASON_SESSION_STARTED 56
#define SWOOP_CMD_REASON_CONSENT_CHANGED 57
#define SWOOP_CMD_REASON_LISTENING_STARTED 58
#define SWOOP_CMD_REASON_VALUE_UNREADABLE 59    /* insertion needs a readable value and selection */
/* Provider failures: 60 + SWOOP_CMD_PROVIDER_* */
#define SWOOP_CMD_REASON_PROVIDER_BASE 60

/* Provider failures reported with swoop_commands_provider_failed */
#define SWOOP_CMD_PROVIDER_CANCELLED 0
#define SWOOP_CMD_PROVIDER_AUTHORIZATION_EXPIRED 1
#define SWOOP_CMD_PROVIDER_PERMISSION_DENIED 2
#define SWOOP_CMD_PROVIDER_QUOTA 3
#define SWOOP_CMD_PROVIDER_UNSUPPORTED_CAPABILITY 4
#define SWOOP_CMD_PROVIDER_INVALID_RESPONSE 5
#define SWOOP_CMD_PROVIDER_REFUSAL 6
#define SWOOP_CMD_PROVIDER_TIMEOUT 7
#define SWOOP_CMD_PROVIDER_NETWORK 8
#define SWOOP_CMD_PROVIDER_RATE_LIMITED 9
#define SWOOP_CMD_PROVIDER_OFFLINE 10
#define SWOOP_CMD_PROVIDER_MISSING_CREDENTIALS 11

/* Intent kinds (decision `intent`) */
#define SWOOP_CMD_INTENT_NONE 0
#define SWOOP_CMD_INTENT_SHOW_SEARCH_FIELD 1
#define SWOOP_CMD_INTENT_FOCUS_SEARCH 2
#define SWOOP_CMD_INTENT_SCROLL 3
#define SWOOP_CMD_INTENT_TYPE 4
#define SWOOP_CMD_INTENT_CLICK 5
#define SWOOP_CMD_INTENT_FIND_SETTINGS 6
#define SWOOP_CMD_INTENT_FIND_SEARCH_AND_TYPE 7
#define SWOOP_CMD_INTENT_OPEN 8             /* outside the local grammar */

/* Native primitives (decision `action`; 0 = none). There is no click, key,
 * shortcut or coordinate primitive: PRESS is the control's own semantic press
 * operation (AXPress on macOS), never a pointer event. */
#define SWOOP_CMD_ACTION_FOCUS 1
#define SWOOP_CMD_ACTION_SCROLL 2           /* one small native increment */
#define SWOOP_CMD_ACTION_OPEN_MENU 3        /* known non-destructive menu only */
#define SWOOP_CMD_ACTION_INSERT_TEXT 4      /* user text from copy_text, once */
/* Since version 9. Only a model proposal (SWOOP_CMD_PROPOSAL_PRESS) plans it,
 * only in Act, only for an eligible ROLE_BUTTON exposing ACTIONS_PRESS with a
 * non-blank label, and always behind single-use approval and a fresh
 * PREPARE_DISPATCH re-read (report FACT_LABEL_CHANGED if the label is no
 * longer the snapshot's). In Guide it is a HIGHLIGHT with reason GUIDE_ONLY.
 * A press has no observable postcondition: after report_dispatch(SUBMITTED)
 * the task ends at once with COMPLETE / UNVERIFIED and UNCERTAIN_EFFECT (no
 * VERIFY, no next goal step, never replayed). NOT_PERFORMED explains
 * NATIVE_FAILED as for any primitive. */
#define SWOOP_CMD_ACTION_PRESS 5            /* one labeled plain button, approved */
#define SWOOP_CMD_ACTION_CONFIRM_FIELD 6    /* AXConfirm on the focused non-secure field, once */

/* Scroll direction (0 = none) */
#define SWOOP_CMD_DIRECTION_UP 1
#define SWOOP_CMD_DIRECTION_DOWN 2

/* Decision cleanup bits: cancel or release before performing the effect */
#define SWOOP_CMD_CLEANUP_HIDE_HIGHLIGHT 1
#define SWOOP_CMD_CLEANUP_CANCEL_PROVIDER 2
#define SWOOP_CMD_CLEANUP_CANCEL_AUDIO 4
#define SWOOP_CMD_CLEANUP_RELEASE_CAPTURE 8
#define SWOOP_CMD_CLEANUP_DISCARD_PAYLOAD 16
#define SWOOP_CMD_CLEANUP_DISCARD_APPROVAL 32

/* Decision flag bits */
#define SWOOP_CMD_FLAG_INCLUDE_IMAGE 1      /* payload carries the one approved image */
#define SWOOP_CMD_FLAG_IMAGE_PIXELS 2       /* bounds are image pixels for geometry_revision */
#define SWOOP_CMD_FLAG_NO_OVERLAY 4         /* give text guidance instead of a highlight */
#define SWOOP_CMD_FLAG_APPROVAL_PAYLOAD 8   /* approval is for an outgoing payload */
#define SWOOP_CMD_FLAG_MODEL_PROPOSED 16
#define SWOOP_CMD_FLAG_RESUMABLE 32
#define SWOOP_CMD_FLAG_UNCERTAIN_EFFECT 64
#define SWOOP_CMD_FLAG_HAS_BOUNDS 128
#define SWOOP_CMD_FLAG_PARTIAL_ELEMENTS 512 /* PREPARE_PAYLOAD only: incomplete control list */
#define SWOOP_CMD_FLAG_STEP_VERIFIED 256  /* one step succeeded, even if a budget ended the task */

/* Element roles. Report MENU_BUTTON only for controls whose exposed
 * operation opens a menu without side effects. */
#define SWOOP_CMD_ROLE_OTHER 1
#define SWOOP_CMD_ROLE_BUTTON 2
#define SWOOP_CMD_ROLE_MENU_BUTTON 3
#define SWOOP_CMD_ROLE_TEXT_FIELD 4
#define SWOOP_CMD_ROLE_SEARCH_FIELD 5
#define SWOOP_CMD_ROLE_TEXT_AREA 6
#define SWOOP_CMD_ROLE_SCROLL_AREA 7
/* Since 10: highlight-only roles. Report them with no ACTIONS bits (a
 * snapshot that sets any is rejected); no primitive is ever supported on
 * them, so Guide can point at them and nothing can act on them. TAB is one
 * tab of a tab group, SWITCH an on/off switch. */
#define SWOOP_CMD_ROLE_CHECK_BOX 8
#define SWOOP_CMD_ROLE_RADIO_BUTTON 9
#define SWOOP_CMD_ROLE_LINK 10
#define SWOOP_CMD_ROLE_TAB 11
#define SWOOP_CMD_ROLE_SWITCH 12

/* Element operations (bits) */
#define SWOOP_CMD_ACTIONS_FOCUS 1
#define SWOOP_CMD_ACTIONS_SCROLL 2
#define SWOOP_CMD_ACTIONS_OPEN_MENU 4
#define SWOOP_CMD_ACTIONS_INSERT_TEXT 8
#define SWOOP_CMD_ACTIONS_PRESS 16          /* since 9: an actionable plain button's press */
#define SWOOP_CMD_ACTIONS_CONFIRM 32        /* non-secure single-line field exposing AXConfirm */

/* Element and fact flags (bits) */
#define SWOOP_CMD_ELEMENT_ENABLED 1
#define SWOOP_CMD_ELEMENT_VISIBLE 2
#define SWOOP_CMD_ELEMENT_SECURE 4
#define SWOOP_CMD_FACT_BLOCKED 8            /* a dialog or sheet obstructs the target */
#define SWOOP_CMD_FACT_VALUE_READABLE 16    /* value bytes supplied; never for secure fields */
#define SWOOP_CMD_FACT_SELECTION_READABLE 32
#define SWOOP_CMD_FACT_SCROLL_READABLE 64
#define SWOOP_CMD_FACT_AT_SCROLL_START 128
#define SWOOP_CMD_FACT_AT_SCROLL_END 256
#define SWOOP_CMD_FACT_MENU_STATE_READABLE 512
#define SWOOP_CMD_FACT_MENU_OPEN 1024
#define SWOOP_CMD_FACT_LABEL_CHANGED 2048   /* since 9: approved label differs from the snapshot's */

#define SWOOP_CMD_SNAPSHOT_COMPLETE 1       /* the enumeration covered the whole window */

/* Remote selection and consent flags */
#define SWOOP_CMD_REMOTE_AVAILABLE 1        /* signed in, verified for structured proposals */
#define SWOOP_CMD_REMOTE_IMAGES 2           /* model verified to accept images */
#define SWOOP_CMD_CONSENT_TEXT 1
#define SWOOP_CMD_CONSENT_IMAGES 2          /* requires TEXT; each image still needs approval */

/* Request sources */
#define SWOOP_CMD_SOURCE_TYPED 1
#define SWOOP_CMD_SOURCE_VOICE 2            /* final transcript only */

/* Dispatch outcomes */
#define SWOOP_CMD_DISPATCH_SUBMITTED 1      /* handed to the OS; may have had an effect */
#define SWOOP_CMD_DISPATCH_NOT_PERFORMED 2  /* cancelled at the boundary or refused before any effect */

/* Input events */
#define SWOOP_CMD_INPUT_POINTER_MOVE 1
#define SWOOP_CMD_INPUT_POINTER_BUTTON 2
#define SWOOP_CMD_INPUT_SCROLL 3
#define SWOOP_CMD_INPUT_KEY 4
#define SWOOP_CMD_DESTINATION_SWOOP_PANEL 1
#define SWOOP_CMD_DESTINATION_TARGET 2
#define SWOOP_CMD_DESTINATION_OTHER_APPLICATION 3
#define SWOOP_CMD_DESTINATION_UNKNOWN 4
#define SWOOP_CMD_PROVENANCE_PHYSICAL 1
#define SWOOP_CMD_PROVENANCE_SELF_GENERATED 2  /* positively identified only */
#define SWOOP_CMD_PROVENANCE_UNKNOWN 3         /* treated as physical */

/* Proposal kinds and field presence bits */
#define SWOOP_CMD_PROPOSAL_HIGHLIGHT 1
#define SWOOP_CMD_PROPOSAL_FOCUS 2
#define SWOOP_CMD_PROPOSAL_SCROLL 3
#define SWOOP_CMD_PROPOSAL_OPEN_MENU 4
#define SWOOP_CMD_PROPOSAL_INSERT_USER_TEXT 5
#define SWOOP_CMD_PROPOSAL_CLARIFY 6
#define SWOOP_CMD_PROPOSAL_DONE 7
#define SWOOP_CMD_PROPOSAL_UNSUPPORTED 8
#define SWOOP_CMD_PROPOSAL_PRESS 9          /* since 9: FIELD_ELEMENT only */
#define SWOOP_CMD_PROPOSAL_CONFIRM_FIELD 10 /* element only: the focused field */
#define SWOOP_CMD_FIELD_ELEMENT 1
#define SWOOP_CMD_FIELD_DIRECTION 2
#define SWOOP_CMD_FIELD_TEXT 4
#define SWOOP_CMD_FIELD_RECT 8

typedef struct SwoopCommands SwoopCommands;

/* 0 in any field selects the built-in default. */
typedef struct SwoopCommandsConfig {
    uint32_t abi_version;            /* SWOOP_COMMANDS_ABI_VERSION */
    uint32_t struct_size;            /* sizeof(SwoopCommandsConfig) */
    uint64_t idle_timeout_ns;        /* 60 s */
    uint64_t approval_timeout_ns;    /* 30 s */
    uint64_t verification_timeout_ns;/* 2 s */
    uint64_t verification_requery_ns;/* 250 ms */
    uint64_t provider_timeout_ns;    /* 10 s */
    uint64_t task_budget_ns;         /* 30 s active, excluding approval waits */
    uint64_t max_recording_ns;       /* 30 s hold; finalization after release is fixed at 5 s */
    uint32_t max_primitives;         /* 8 */
    uint32_t max_model_requests;     /* 3 */
    uint32_t max_resolutions;        /* 4 */
    uint32_t reserved;               /* 0 */
} SwoopCommandsConfig;

/* Window points, top-left origin of the selected window. */
typedef struct SwoopCommandRect {
    double x;
    double y;
    double width;
    double height;
} SwoopCommandRect;

typedef struct SwoopCommandDecision {
    uint64_t session_id;
    uint64_t generation;         /* re-check at native dispatch */
    uint64_t request_id;         /* QUERY_ELEMENTS, READ_FACTS, PREPARE_PAYLOAD, TRANSMIT */
    uint64_t action_id;          /* PREPARE_DISPATCH, PERFORM, VERIFY, action approvals */
    uint64_t approval_id;        /* REQUEST_APPROVAL */
    uint64_t element_id;
    uint64_t geometry_revision;  /* revision `bounds` belong to */
    uint64_t deadline_ns;        /* poll by then; SWOOP_CMD_NO_DEADLINE if none */
    SwoopCommandRect bounds;     /* valid with SWOOP_CMD_FLAG_HAS_BOUNDS */
    uint32_t effect;             /* SWOOP_CMD_EFFECT_* */
    uint32_t reason;             /* SWOOP_CMD_REASON_* */
    uint32_t state;              /* SWOOP_CMD_STATE_* after the decision */
    uint32_t mode;               /* SWOOP_CMD_MODE_* */
    uint32_t intent;             /* SWOOP_CMD_INTENT_* */
    uint32_t action;             /* SWOOP_CMD_ACTION_* or 0 */
    uint32_t direction;          /* SWOOP_CMD_DIRECTION_* or 0 */
    uint32_t cleanup;            /* SWOOP_CMD_CLEANUP_* bits */
    uint32_t flags;              /* SWOOP_CMD_FLAG_* bits */
    uint32_t candidate_count;    /* copy with swoop_commands_copy_candidates */
    uint32_t text_length;        /* copy with swoop_commands_copy_text */
    uint32_t capability;         /* SWOOP_CMD_CAP_* or SWOOP_CMD_NO_CAPABILITY */
} SwoopCommandDecision;

typedef struct SwoopCommandElement {
    uint64_t id;                 /* non-zero, unique, session-scoped; never a raw OS handle */
    uint64_t parent_id;          /* nearest reported ancestor or 0 */
    SwoopCommandRect bounds;
    uint32_t role;               /* SWOOP_CMD_ROLE_* */
    uint32_t actions;            /* SWOOP_CMD_ACTIONS_* bits */
    uint32_t flags;              /* SWOOP_CMD_ELEMENT_* bits */
    uint32_t label_offset;       /* approved label: bytes in the snapshot label buffer */
    uint32_t label_length;       /* 0 = no label */
    uint32_t reserved;
} SwoopCommandElement;

typedef struct SwoopCommandSnapshot {
    uint64_t request_id;         /* from QUERY_ELEMENTS */
    uint64_t generation;         /* from QUERY_ELEMENTS */
    uint64_t observation_sequence;
    uint64_t geometry_revision;
    uint64_t focused_element_id; /* 0 = unknown */
    uint32_t flags;              /* SWOOP_CMD_SNAPSHOT_COMPLETE */
    uint32_t reserved;
} SwoopCommandSnapshot;

/* A fresh re-read of one element. The field value, when readable, is passed
 * separately as UTF-8 bytes; selection offsets are UTF-8 bytes into it. */
typedef struct SwoopCommandFacts {
    uint64_t element_id;
    uint64_t observation_sequence; /* evidence must be newer than pre-dispatch facts */
    uint64_t geometry_revision;
    uint64_t focused_element_id;   /* 0 = unknown */
    SwoopCommandRect bounds;
    double scroll_position;        /* with SCROLL_READABLE; increases downwards */
    uint32_t selection_start;      /* with SELECTION_READABLE, else 0 */
    uint32_t selection_length;     /* with SELECTION_READABLE, else 0 */
    uint32_t role;
    uint32_t actions;
    uint32_t flags;                /* SWOOP_CMD_ELEMENT_* | SWOOP_CMD_FACT_* bits */
    uint32_t reserved;
} SwoopCommandFacts;

/* A decoded, untrusted provider proposal. Absent fields must be zero. */
typedef struct SwoopCommandProposal {
    uint64_t request_id;         /* from TRANSMIT */
    uint64_t generation;         /* from TRANSMIT */
    SwoopCommandRect rect;       /* normalized 0...1 in the supplied image (FIELD_RECT) */
    uint32_t kind;               /* SWOOP_CMD_PROPOSAL_* */
    uint32_t fields;             /* SWOOP_CMD_FIELD_* bits present */
    uint32_t element_ref;        /* 1-based index into the supplied candidates */
    uint32_t direction;          /* SWOOP_CMD_DIRECTION_* */
    uint32_t text_offset;        /* UTF-8 byte range of the request text (copy_text) */
    uint32_t text_length;
} SwoopCommandProposal;

typedef struct SwoopRemoteSelection {
    uint64_t connection_id;      /* opaque, 0 = none */
    uint64_t model_id;           /* opaque, 0 = none */
    uint32_t flags;              /* SWOOP_CMD_REMOTE_* */
    uint32_t reserved;
} SwoopRemoteSelection;

typedef struct SwoopCommandImage {
    uint64_t geometry_revision;
    uint32_t width;              /* pixels of the image actually in the payload */
    uint32_t height;
} SwoopCommandImage;

/* ABI introspection. Size and align return 0 for an unknown tag. */
uint32_t swoop_commands_abi_version(void);
size_t swoop_commands_struct_size(uint32_t struct_tag);
size_t swoop_commands_struct_align(uint32_t struct_tag);

/* Lifecycle. `config` may be NULL for defaults. destroy accepts NULL. */
SwoopCommandStatus swoop_commands_create(const SwoopCommandsConfig *config, SwoopCommands **out_handle);
void swoop_commands_destroy(SwoopCommands *handle);
/* Any out pointer may be NULL. */
SwoopCommandStatus swoop_commands_state(SwoopCommands *handle, uint32_t *out_state,
                                        uint32_t *out_mode, uint64_t *out_generation);

/* Session: start a fresh Guide session for a selected target; stop never fails. */
SwoopCommandStatus swoop_commands_start(SwoopCommands *handle, uint64_t session_id, uint64_t target_id,
                                        uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_stop(SwoopCommands *handle, uint64_t now_ns, SwoopCommandDecision *out);
/* Settings changes (set_capabilities, set_mode, set_remote, set_consent) apply
 * deadlines reached at now_ns first: an idle session whose deadline is reached
 * exactly ends (ENDED / IDLE_EXPIRED) and is never revived into Act or given
 * consent. A task deadline reached at the same instant keeps its cleanup and
 * UNCERTAIN_EFFECT in the change's decision.
 *
 * Any transition that cancels an outstanding PERFORM (stop, start over a
 * session, target loss, a mode or provider change) returns a new generation
 * and UNCERTAIN_EFFECT, and the action stays outstanding across a new session:
 * requests wait for its report_dispatch (see submit_request). */
/* `status` holds exactly SWOOP_CMD_CAPABILITY_SLOTS bytes. Losing an Act
 * capability returns to Guide and, while LISTENING, discards the draft
 * (CAPABILITY_LOST, CANCEL_AUDIO) even if transcription still works. Losing
 * credential storage with remote work ends it with REMOTE_UNAVAILABLE and
 * capability CREDENTIAL_STORAGE; a simultaneous Act loss shows as mode GUIDE. */
SwoopCommandStatus swoop_commands_set_capabilities(SwoopCommands *handle, const uint8_t *status, size_t count,
                                                   uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_set_mode(SwoopCommands *handle, uint32_t mode, uint64_t now_ns,
                                           SwoopCommandDecision *out);
/* A geometry change while a PERFORM is outstanding interrupts (EFFECT_INTERRUPTED,
 * reason TARGET_CHANGED, new generation, UNCERTAIN_EFFECT): the dispatcher must
 * refuse the primitive, and resume stays refused until report_dispatch. */
SwoopCommandStatus swoop_commands_update_geometry(SwoopCommands *handle, uint64_t geometry_revision,
                                                  uint64_t now_ns, SwoopCommandDecision *out);

/* Remote assistance selection and per-session consent */
SwoopCommandStatus swoop_commands_set_remote(SwoopCommands *handle, const SwoopRemoteSelection *selection,
                                             uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_set_consent(SwoopCommands *handle, uint64_t connection_id, uint64_t model_id,
                                              uint32_t consent_flags, uint64_t now_ns,
                                              SwoopCommandDecision *out);

/* Voice. Partial transcripts never cross the ABI. begin starts LISTENING with
 * a deadline at the recording limit. release (the trigger went up, before the
 * limit) keeps LISTENING and moves the deadline to 5 s after the release, so
 * the final transcript may arrive after the recording limit. Reaching either
 * deadline exactly discards the draft (VOICE_FAILED). A repeated release or
 * one outside LISTENING changes nothing. A final transcript is accepted with
 * swoop_commands_submit_request(SOURCE_VOICE) whether or not release was
 * reported. */
SwoopCommandStatus swoop_commands_begin_listening(SwoopCommands *handle, uint64_t now_ns,
                                                  SwoopCommandDecision *out);
/* Since version 11. begin_listening for speech that may replace a resumable
 * interrupted task (a correction of it). begin_listening discards any task;
 * this keeps a resumable INTERRUPTED task, paused, until the final transcript
 * starts a new task. Cancel, failure, either deadline, a capability loss that
 * ends the draft, or a transcript the grammar rejects returns to INTERRUPTED
 * with RESUMABLE, the task as it was. Mode, provider, consent and capability
 * rules apply to the kept task as in INTERRUPTED (the draft goes on unless the
 * rule ends it). A non-resumable interruption is discarded as by
 * begin_listening. While a task is kept, every LISTENING decision carries
 * RESUMABLE. */
SwoopCommandStatus swoop_commands_begin_listening_keeping_task(SwoopCommands *handle, uint64_t now_ns,
                                                               SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_release_listening(SwoopCommands *handle, uint64_t now_ns,
                                                    SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_cancel_listening(SwoopCommands *handle, uint64_t now_ns,
                                                   SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_listening_failed(SwoopCommands *handle, uint64_t now_ns,
                                                   SwoopCommandDecision *out);

/* Requests. Typed in READY or INTERRUPTED; voice (final transcript) in LISTENING.
 * While a PERFORM's dispatch result is outstanding (after an interruption,
 * timeout, loss, mode or provider change, stop, or a restart in a new
 * session), requests and begin_listening return SWOOP_CMD_ERR_INVALID_STATE
 * until report_dispatch. A decision that ends a task with PERFORM outstanding
 * carries a new generation and UNCERTAIN_EFFECT. */
SwoopCommandStatus swoop_commands_submit_request(SwoopCommands *handle, const uint8_t *text, size_t length,
                                                 uint32_t source, uint64_t now_ns, SwoopCommandDecision *out);
/* Goals (since version 8). Exactly the arguments, sources, states, statuses
 * and lifecycle rules of submit_request, but the local grammar never
 * interprets the text, even when it spells a known command ("focus search",
 * "type ..."): every goal takes the open path, and the decision's intent is
 * SWOOP_CMD_INTENT_OPEN. The text is only validated: more than 8192 bytes is
 * CLARIFY / REQUEST_TOO_LONG, whitespace only is CLARIFY / EMPTY_REQUEST, and
 * a line break (outer ones included), a bidirectional control or another
 * control character except horizontal whitespace is CLARIFY /
 * CONTROL_CHARACTER; nothing is queried or transmitted for those. Without a
 * ready remote selection and text consent a goal ends with EXPLAIN /
 * UNRECOGNIZED, as an open request does. Otherwise it is planned only through
 * fresh QUERY_ELEMENTS observations, exact PREPARE_PAYLOAD / TRANSMIT payloads
 * (image payloads need approval), validated model proposals and the same
 * Guide/Act, approval, fact, dispatch and verification rules as any other
 * action; each verified step queries the window again before the next
 * proposal, within the primitive, model request, resolution and time budgets.
 * submit_request is unchanged. */
SwoopCommandStatus swoop_commands_submit_goal(SwoopCommands *handle, const uint8_t *text, size_t length,
                                              uint32_t source, uint64_t now_ns, SwoopCommandDecision *out);
/* Answers QUERY_ELEMENTS. `labels` is one buffer referenced by element label ranges.
 * Ranges, tags and UTF-8 are checked first; content (duplicate or zero IDs,
 * bounds, label characters) is checked after the stale check, and a malformed
 * current snapshot cancels its task (SWOOP_CMD_ERR_INVALID_ARGUMENT). */
SwoopCommandStatus swoop_commands_submit_elements(SwoopCommands *handle, const SwoopCommandSnapshot *snapshot,
                                                  const SwoopCommandElement *elements, size_t element_count,
                                                  const uint8_t *labels, size_t labels_length,
                                                  uint64_t now_ns, SwoopCommandDecision *out);

/* Facts, approval, dispatch and evidence. `value` is required iff the facts
 * carry SWOOP_CMD_FACT_VALUE_READABLE. Insertion facts (approval and dispatch)
 * must carry a readable value and a valid selection, both, else
 * VALUE_UNREADABLE and nothing is approved or performed. Evidence after the
 * insertion is held to less: unreadable evidence waits, and at the deadline
 * the outcome is COMPLETE / UNVERIFIED with UNCERTAIN_EFFECT (never a replay).
 * Dispatch facts after an approval must have a newer observation_sequence
 * than the approved facts, else TARGET_CHANGED and nothing is performed.
 * CONFIRM_FIELD facts must show the field focused (else FOCUS_CHANGED) with a
 * readable value (else VALUE_UNREADABLE), and at dispatch the value approved
 * (else TARGET_CHANGED). Only a response of the field verifies it: its value
 * changed, focus moved to another element, it was hidden or became blocked.
 * Anything else ends COMPLETE / UNVERIFIED at the deadline; a verified
 * submission completes the task. Neither is ever repeated. */
SwoopCommandStatus swoop_commands_submit_facts(SwoopCommands *handle, uint64_t request_id, uint64_t generation,
                                               const SwoopCommandFacts *facts, const uint8_t *value,
                                               size_t value_length, uint64_t now_ns, SwoopCommandDecision *out);
/* `payload_digest` must match payload_ready for payload approvals, else ignored. */
SwoopCommandStatus swoop_commands_approve(SwoopCommands *handle, uint64_t approval_id, uint64_t payload_digest,
                                          uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_reject(SwoopCommands *handle, uint64_t approval_id, uint64_t now_ns,
                                         SwoopCommandDecision *out);
/* The dispatch boundary: only an EFFECT_PERFORM result authorizes the primitive. */
SwoopCommandStatus swoop_commands_authorize_dispatch(SwoopCommands *handle, uint64_t action_id,
                                                     uint64_t generation, const SwoopCommandFacts *facts,
                                                     const uint8_t *value, size_t value_length,
                                                     uint64_t now_ns, SwoopCommandDecision *out);
/* Always processed, even after the task, mode, provider or session changed
 * and with no session at all; deadlines never pre-empt it. Only the
 * outstanding action's report releases new work. A late one returns
 * STALE_RESULT_IGNORED, with UNCERTAIN_EFFECT when SUBMITTED. Any other ID
 * (duplicate, unknown, zero) returns STALE_RESULT_IGNORED and changes nothing. */
SwoopCommandStatus swoop_commands_report_dispatch(SwoopCommands *handle, uint64_t action_id, uint32_t outcome,
                                                  uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_submit_evidence(SwoopCommands *handle, uint64_t action_id,
                                                  uint64_t generation, const SwoopCommandFacts *facts,
                                                  const uint8_t *value, size_t value_length,
                                                  uint64_t now_ns, SwoopCommandDecision *out);

/* Remote payloads and proposals. `image` is NULL for a text-only payload;
 * `digest` (non-zero) identifies the exact outbound bytes. */
SwoopCommandStatus swoop_commands_payload_ready(SwoopCommands *handle, uint64_t request_id, uint64_t generation,
                                                uint64_t digest, const SwoopCommandImage *image,
                                                uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_provider_failed(SwoopCommands *handle, uint64_t request_id,
                                                  uint64_t generation, uint32_t failure, uint64_t now_ns,
                                                  SwoopCommandDecision *out);
/* `explanation` is display-only model text (may be NULL when length is 0). */
SwoopCommandStatus swoop_commands_submit_proposal(SwoopCommands *handle, const SwoopCommandProposal *proposal,
                                                  const uint8_t *explanation, size_t explanation_length,
                                                  uint64_t now_ns, SwoopCommandDecision *out);

/* Interruption and time */
SwoopCommandStatus swoop_commands_input(SwoopCommands *handle, uint32_t kind, uint32_t destination,
                                        uint32_t provenance, uint64_t now_ns, SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_escape(SwoopCommands *handle, uint64_t now_ns, SwoopCommandDecision *out);
/* An interruption discards the candidates. resume keeps only the request and
 * its budgets: every element, label, bound, focus, geometry revision, image
 * and proposal observed before the interruption is forgotten, and the task
 * resolves from fresh observation in the current mode. Without semantic
 * access a resumed remote request prepares a payload with no elements
 * (candidate_count 0); the adapter must not describe controls it enumerated
 * earlier. */
SwoopCommandStatus swoop_commands_resume(SwoopCommands *handle, uint64_t now_ns, SwoopCommandDecision *out);
/* The user edited the request draft in Swoop's panel (typing, deleting or
 * pasting; not focus, caret movement or programmatic changes). In READY it
 * restarts the idle timeout (see the decision's deadline_ns); in every other
 * state it changes nothing: no task, approval, provider, verification or
 * recording deadline, no generation and no outstanding PERFORM. A deadline
 * reached at now_ns applies first, so an expired session ends (ENDED /
 * IDLE_EXPIRED) and is never revived. Without a session it returns NONE. */
SwoopCommandStatus swoop_commands_draft_edited(SwoopCommands *handle, uint64_t now_ns,
                                               SwoopCommandDecision *out);
SwoopCommandStatus swoop_commands_poll(SwoopCommands *handle, uint64_t now_ns, SwoopCommandDecision *out);

/* Copy-out helpers. Both always report the full size. They return
 * SWOOP_CMD_ERR_CAPACITY when the buffer is NULL or too small and
 * copy_text returns SWOOP_CMD_ERR_STALE when `id` is not current.
 * copy_text: the request (payload request or approval ID), the literal
 * (insertion request, approval or action ID) or, for a CONFIRM_FIELD
 * approval ID, the field contents that would be submitted. The text lives in
 * memory only until the task ends; never log or persist it. */
SwoopCommandStatus swoop_commands_copy_text(SwoopCommands *handle, uint64_t id, uint8_t *buffer,
                                            size_t capacity, size_t *out_length);
SwoopCommandStatus swoop_commands_copy_candidates(SwoopCommands *handle, uint64_t *ids, size_t capacity,
                                                  size_t *out_count);

#ifdef __cplusplus
}
#endif

#endif /* SWOOP_COMMANDS_H */

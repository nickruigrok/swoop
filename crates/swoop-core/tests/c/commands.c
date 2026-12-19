/*
 * Compiles include/swoop_commands.h with a C compiler, links the static
 * library and checks layout, a Guide and Act lifecycle and a multi-step
 * free-form goal through the ABI.
 *
 * Build alone to prove the header is self-contained, and again with
 * -DSWOOP_COMMANDS_WITH_CORE_HEADER to prove it coexists with swoop.h:
 *
 *   cc -std=c11 -Wall -Wextra -Werror -I crates/swoop-core/include \
 *      crates/swoop-core/tests/c/commands.c target/release/libswoop_core.a
 *
 * SPDX-License-Identifier: AGPL-3.0-only
 */
#ifdef SWOOP_COMMANDS_WITH_CORE_HEADER
#include "swoop.h"
#endif
#include "swoop_commands.h"
#ifdef SWOOP_COMMANDS_WITH_CORE_HEADER
#include "swoop.h" /* include guards make either order work */
#endif

#include <stdalign.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition)                                                                  \
    do {                                                                                  \
        if (!(condition)) {                                                               \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            exit(1);                                                                      \
        }                                                                                 \
    } while (0)

#define CHECK_LAYOUT(tag, type, size, align)                    \
    do {                                                        \
        _Static_assert(sizeof(type) == (size), #type " size");    \
        _Static_assert(alignof(type) == (align), #type " align"); \
        CHECK(swoop_commands_struct_size(tag) == sizeof(type));   \
        CHECK(swoop_commands_struct_align(tag) == alignof(type)); \
    } while (0)

static uint64_t now_ns = 0;
static uint64_t tick(void) {
    now_ns += 1000000;
    return now_ns;
}

static SwoopCommands *started(uint32_t mode) {
    SwoopCommands *h = NULL;
    SwoopCommandDecision d;
    uint8_t slots[SWOOP_CMD_CAPABILITY_SLOTS];
    memset(slots, 3, sizeof slots);
    memset(slots, 0, SWOOP_CMD_CAP_CREDENTIAL_STORAGE + 1);
    CHECK(swoop_commands_create(NULL, &h) == SWOOP_CMD_OK);
    CHECK(swoop_commands_set_capabilities(h, slots, sizeof slots, tick(), &d) == SWOOP_CMD_OK);
    CHECK(swoop_commands_start(h, 1, 42, tick(), &d) == SWOOP_CMD_OK);
    CHECK(d.state == SWOOP_CMD_STATE_READY && d.mode == SWOOP_CMD_MODE_GUIDE);
    CHECK(swoop_commands_set_mode(h, mode, tick(), &d) == SWOOP_CMD_OK);
    CHECK(d.mode == mode);
    return h;
}

static const char LABELS[] = "SearchFilters";

static SwoopCommandStatus answer(SwoopCommands *h, SwoopCommandDecision *d) {
    SwoopCommandElement elements[2];
    memset(elements, 0, sizeof elements);
    elements[0].id = 11;
    elements[0].bounds = (SwoopCommandRect){10.0, 10.0, 120.0, 22.0};
    elements[0].role = SWOOP_CMD_ROLE_SEARCH_FIELD;
    elements[0].actions = SWOOP_CMD_ACTIONS_FOCUS | SWOOP_CMD_ACTIONS_INSERT_TEXT;
    elements[0].flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
    elements[0].label_offset = 0;
    elements[0].label_length = 6;
    elements[1].id = 12;
    elements[1].bounds = (SwoopCommandRect){200.0, 10.0, 80.0, 22.0};
    elements[1].role = SWOOP_CMD_ROLE_MENU_BUTTON;
    elements[1].actions = SWOOP_CMD_ACTIONS_OPEN_MENU;
    elements[1].flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
    elements[1].label_offset = 6;
    elements[1].label_length = 7;
    SwoopCommandSnapshot snapshot;
    memset(&snapshot, 0, sizeof snapshot);
    snapshot.request_id = d->request_id;
    snapshot.generation = d->generation;
    snapshot.observation_sequence = 1;
    snapshot.geometry_revision = 1;
    snapshot.flags = SWOOP_CMD_SNAPSHOT_COMPLETE;
    return swoop_commands_submit_elements(h, &snapshot, elements, 2, (const uint8_t *)LABELS,
                                          strlen(LABELS), tick(), d);
}

static SwoopCommandStatus request(SwoopCommands *h, const char *text, SwoopCommandDecision *d) {
    return swoop_commands_submit_request(h, (const uint8_t *)text, strlen(text), SWOOP_CMD_SOURCE_TYPED,
                                         tick(), d);
}

static SwoopCommandStatus goal(SwoopCommands *h, const char *text, SwoopCommandDecision *d) {
    return swoop_commands_submit_goal(h, (const uint8_t *)text, strlen(text), SWOOP_CMD_SOURCE_TYPED, tick(), d);
}

/* Facts for the search field from `answer` under keyboard focus `focused`. */
static SwoopCommandFacts search_facts(uint64_t sequence, uint64_t focused) {
    SwoopCommandFacts facts;
    memset(&facts, 0, sizeof facts);
    facts.element_id = 11;
    facts.observation_sequence = sequence;
    facts.geometry_revision = 1;
    facts.focused_element_id = focused;
    facts.bounds = (SwoopCommandRect){10.0, 10.0, 120.0, 22.0};
    facts.role = SWOOP_CMD_ROLE_SEARCH_FIELD;
    facts.actions = SWOOP_CMD_ACTIONS_FOCUS | SWOOP_CMD_ACTIONS_INSERT_TEXT;
    facts.flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
    return facts;
}

/* Sends the text-only payload for `d` and answers it with one proposal. */
static void propose(SwoopCommands *h, SwoopCommandDecision *d, uint32_t kind, uint32_t fields) {
    CHECK(d->effect == SWOOP_CMD_EFFECT_PREPARE_PAYLOAD && !(d->flags & SWOOP_CMD_FLAG_INCLUDE_IMAGE));
    CHECK(swoop_commands_payload_ready(h, d->request_id, d->generation, 0xfeed, NULL, tick(), d) == SWOOP_CMD_OK);
    CHECK(d->effect == SWOOP_CMD_EFFECT_TRANSMIT);
    SwoopCommandProposal proposal;
    memset(&proposal, 0, sizeof proposal);
    proposal.request_id = d->request_id;
    proposal.generation = d->generation;
    proposal.kind = kind;
    proposal.fields = fields;
    proposal.element_ref = (fields & SWOOP_CMD_FIELD_ELEMENT) ? 1 : 0;
    CHECK(swoop_commands_submit_proposal(h, &proposal, NULL, 0, tick(), d) == SWOOP_CMD_OK);
}

int main(void) {
    CHECK(swoop_commands_abi_version() == SWOOP_COMMANDS_ABI_VERSION);
    _Static_assert(SWOOP_COMMANDS_ABI_VERSION == 11, "listening that keeps an interrupted task");
    _Static_assert(SWOOP_CMD_ROLE_CHECK_BOX == 8 && SWOOP_CMD_ROLE_RADIO_BUTTON == 9 && SWOOP_CMD_ROLE_LINK == 10
                       && SWOOP_CMD_ROLE_TAB == 11 && SWOOP_CMD_ROLE_SWITCH == 12,
                   "highlight-only roles");
    _Static_assert(SWOOP_CMD_ACTION_PRESS == 5 && SWOOP_CMD_ACTIONS_PRESS == 16, "press primitive");
    _Static_assert(SWOOP_CMD_PROPOSAL_PRESS == 9 && SWOOP_CMD_FACT_LABEL_CHANGED == 2048, "press proposal");
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_CONFIG, SwoopCommandsConfig, 80, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_RECT, SwoopCommandRect, 32, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_DECISION, SwoopCommandDecision, 144, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_ELEMENT, SwoopCommandElement, 72, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_SNAPSHOT, SwoopCommandSnapshot, 48, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_FACTS, SwoopCommandFacts, 96, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_PROPOSAL, SwoopCommandProposal, 72, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_REMOTE_SELECTION, SwoopRemoteSelection, 24, 8);
    CHECK_LAYOUT(SWOOP_CMD_STRUCT_IMAGE, SwoopCommandImage, 16, 8);
    CHECK(offsetof(SwoopCommandDecision, bounds) == 64);
    CHECK(offsetof(SwoopCommandDecision, effect) == 96);
    CHECK(offsetof(SwoopCommandDecision, capability) == 140);
    CHECK(offsetof(SwoopCommandElement, role) == 48);
    CHECK(offsetof(SwoopCommandFacts, scroll_position) == 64);
    CHECK(offsetof(SwoopCommandFacts, flags) == 88);
    CHECK(offsetof(SwoopCommandProposal, kind) == 48);
    CHECK(swoop_commands_struct_size(0) == 0);
    CHECK(swoop_commands_struct_align(12345) == 0);

#ifdef SWOOP_COMMANDS_WITH_CORE_HEADER
    /* Shared meanings stay identical when both headers are in one module. */
    _Static_assert(SWOOP_CMD_OK == SWOOP_OK, "status");
    _Static_assert(SWOOP_CMD_ERR_INVALID_ARGUMENT == SWOOP_ERR_INVALID_ARGUMENT, "status");
    _Static_assert(SWOOP_CMD_ERR_PANIC == SWOOP_ERR_PANIC, "status");
    _Static_assert(SWOOP_CMD_CAPABILITY_SLOTS == SWOOP_CAPABILITY_SLOTS, "slots");
    _Static_assert(SWOOP_CMD_CAP_TAKEOVER_DETECTION == SWOOP_CAP_TAKEOVER_DETECTION, "slot");
    _Static_assert(SWOOP_CMD_CAP_CREDENTIAL_STORAGE == SWOOP_CAP_CREDENTIAL_STORAGE, "slot");
    CHECK(swoop_abi_version() == SWOOP_ABI_VERSION);
#endif

    /* Repeated create and destroy, null handling and config validation. */
    for (int i = 0; i < 1000; i++) {
        SwoopCommands *h = NULL;
        CHECK(swoop_commands_create(NULL, &h) == SWOOP_CMD_OK && h != NULL);
        swoop_commands_destroy(h);
    }
    swoop_commands_destroy(NULL);
    {
        SwoopCommands *h = NULL;
        SwoopCommandsConfig config;
        memset(&config, 0, sizeof config);
        config.abi_version = SWOOP_COMMANDS_ABI_VERSION;
        config.struct_size = (uint32_t)sizeof config;
        config.max_primitives = 4;
        CHECK(swoop_commands_create(&config, &h) == SWOOP_CMD_OK);
        swoop_commands_destroy(h);
        config.abi_version = 0;
        CHECK(swoop_commands_create(&config, &h) == SWOOP_CMD_ERR_ABI_MISMATCH && h == NULL);
        SwoopCommandDecision d;
        CHECK(swoop_commands_poll(NULL, 0, &d) == SWOOP_CMD_ERR_NULL_POINTER);
    }

    /* Guide: highlight only, never a dispatch. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_GUIDE);
        SwoopCommandDecision d;
        CHECK(request(h, "Focus  SEARCH", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS);
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_HIGHLIGHT && d.reason == SWOOP_CMD_REASON_GUIDE_ONLY);
        CHECK(d.element_id == 11 && (d.flags & SWOOP_CMD_FLAG_HAS_BOUNDS) && d.bounds.width == 120.0);
        CHECK(d.state == SWOOP_CMD_STATE_READY && d.intent == SWOOP_CMD_INTENT_FOCUS_SEARCH);

        CHECK(request(h, "type", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_CLARIFY && d.reason == SWOOP_CMD_REASON_LITERAL_EMPTY);
        CHECK(request(h, "open my email", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_EXPLAIN && d.reason == SWOOP_CMD_REASON_UNRECOGNIZED);

        /* A goal is never read by the local grammar: without remote consent a
         * known command is UNRECOGNIZED, exactly like an open request. */
        CHECK(goal(h, "Focus  SEARCH", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_EXPLAIN && d.reason == SWOOP_CMD_REASON_UNRECOGNIZED);
        CHECK(d.intent == SWOOP_CMD_INTENT_OPEN && d.state == SWOOP_CMD_STATE_READY);
        CHECK(goal(h, "type", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_EXPLAIN && d.reason == SWOOP_CMD_REASON_UNRECOGNIZED);
        CHECK(goal(h, "open\nmail", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_CLARIFY && d.reason == SWOOP_CMD_REASON_CONTROL_CHARACTER);
        CHECK(goal(h, " \t ", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_CLARIFY && d.reason == SWOOP_CMD_REASON_EMPTY_REQUEST);
        /* The same boundary as submit_request. */
        CHECK(swoop_commands_submit_goal(h, NULL, 4, SWOOP_CMD_SOURCE_TYPED, tick(), &d) ==
              SWOOP_CMD_ERR_NULL_POINTER);
        CHECK(swoop_commands_submit_goal(h, (const uint8_t *)"x", 1, 9, tick(), &d) == SWOOP_CMD_ERR_INVALID_ARGUMENT);
        CHECK(swoop_commands_submit_goal(h, (const uint8_t *)"x", 1, SWOOP_CMD_SOURCE_VOICE, tick(), &d) ==
              SWOOP_CMD_ERR_INVALID_STATE);
        CHECK(swoop_commands_submit_goal(h, (const uint8_t *)"x", 1, SWOOP_CMD_SOURCE_TYPED, tick(), NULL) ==
              SWOOP_CMD_ERR_NULL_POINTER);
        CHECK(swoop_commands_stop(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_ENDED && d.state == SWOOP_CMD_STATE_INACTIVE);
        swoop_commands_destroy(h);
    }

    /* Act: open a known menu, interrupt a second attempt, verify the first. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_ACT);
        SwoopCommandDecision d;
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_OK);
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PREPARE_DISPATCH && d.action == SWOOP_CMD_ACTION_OPEN_MENU);

        SwoopCommandFacts facts;
        memset(&facts, 0, sizeof facts);
        facts.element_id = 12;
        facts.observation_sequence = 2;
        facts.geometry_revision = 1;
        facts.bounds = (SwoopCommandRect){200.0, 10.0, 80.0, 22.0};
        facts.role = SWOOP_CMD_ROLE_MENU_BUTTON;
        facts.actions = SWOOP_CMD_ACTIONS_OPEN_MENU;
        facts.flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
        CHECK(swoop_commands_authorize_dispatch(h, d.action_id, d.generation, &facts, NULL, 0, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PERFORM);
        uint64_t action = d.action_id;
        CHECK(swoop_commands_report_dispatch(h, action, SWOOP_CMD_DISPATCH_SUBMITTED, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_VERIFY && d.state == SWOOP_CMD_STATE_VERIFYING);
        facts.observation_sequence = 3;
        facts.flags |= SWOOP_CMD_FACT_MENU_STATE_READABLE | SWOOP_CMD_FACT_MENU_OPEN;
        CHECK(swoop_commands_submit_evidence(h, action, d.generation, &facts, NULL, 0, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_COMPLETE && d.reason == SWOOP_CMD_REASON_VERIFIED);

        /* Physical input during resolution interrupts; the old request is stale. */
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_OK);
        SwoopCommandDecision query = d;
        CHECK(swoop_commands_input(h, SWOOP_CMD_INPUT_KEY, SWOOP_CMD_DESTINATION_TARGET,
                                   SWOOP_CMD_PROVENANCE_PHYSICAL, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_INTERRUPTED && (d.flags & SWOOP_CMD_FLAG_RESUMABLE));
        CHECK(answer(h, &query) == SWOOP_CMD_OK);
        CHECK(query.effect == SWOOP_CMD_EFFECT_NONE && query.reason == SWOOP_CMD_REASON_STALE_RESULT_IGNORED);
        CHECK(swoop_commands_resume(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS && d.reason == SWOOP_CMD_REASON_RESUMED);

        uint32_t state = 0, mode = 0;
        uint64_t generation = 0;
        CHECK(swoop_commands_state(h, &state, &mode, &generation) == SWOOP_CMD_OK);
        CHECK(state == SWOOP_CMD_STATE_RESOLVING && mode == SWOOP_CMD_MODE_ACT && generation == d.generation);
        swoop_commands_destroy(h);
    }

    /* A free-form goal in Act with text consent: every step is a validated,
     * approved model proposal, and each verified step observes the window
     * again before the next proposal. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_ACT);
        SwoopCommandDecision d;
        SwoopRemoteSelection selection;
        memset(&selection, 0, sizeof selection);
        selection.connection_id = 5;
        selection.model_id = 6;
        selection.flags = SWOOP_CMD_REMOTE_AVAILABLE;
        CHECK(swoop_commands_set_remote(h, &selection, tick(), &d) == SWOOP_CMD_OK);
        CHECK(swoop_commands_set_consent(h, 5, 6, SWOOP_CMD_CONSENT_TEXT, tick(), &d) == SWOOP_CMD_OK);

        const char *text = "focus search";
        CHECK(goal(h, text, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS && d.intent == SWOOP_CMD_INTENT_OPEN);
        uint64_t first_query = d.request_id;
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PREPARE_PAYLOAD && d.text_length == strlen(text));
        uint8_t buffer[16];
        size_t length = 0;
        CHECK(swoop_commands_copy_text(h, d.request_id, buffer, sizeof buffer, &length) == SWOOP_CMD_OK);
        CHECK(length == strlen(text) && memcmp(buffer, text, length) == 0);

        /* Step 1: focus the search field, approved and verified. */
        propose(h, &d, SWOOP_CMD_PROPOSAL_FOCUS, SWOOP_CMD_FIELD_ELEMENT);
        CHECK(d.effect == SWOOP_CMD_EFFECT_READ_FACTS && d.action == SWOOP_CMD_ACTION_FOCUS);
        CHECK(d.element_id == 11 && (d.flags & SWOOP_CMD_FLAG_MODEL_PROPOSED));
        SwoopCommandFacts facts = search_facts(2, 0);
        CHECK(swoop_commands_submit_facts(h, d.request_id, d.generation, &facts, NULL, 0, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_REQUEST_APPROVAL);
        CHECK(swoop_commands_approve(h, d.approval_id, 0, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PREPARE_DISPATCH);
        facts = search_facts(3, 0);
        CHECK(swoop_commands_authorize_dispatch(h, d.action_id, d.generation, &facts, NULL, 0, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PERFORM);
        uint64_t action = d.action_id;
        CHECK(swoop_commands_report_dispatch(h, action, SWOOP_CMD_DISPATCH_SUBMITTED, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_VERIFY);
        facts = search_facts(4, 11);
        CHECK(swoop_commands_submit_evidence(h, action, d.generation, &facts, NULL, 0, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS && d.reason == SWOOP_CMD_REASON_STEP_VERIFIED);
        CHECK(d.request_id > first_query && d.intent == SWOOP_CMD_INTENT_OPEN);

        /* Step 2: the fresh observation goes to the model, which is done. */
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        propose(h, &d, SWOOP_CMD_PROPOSAL_DONE, 0);
        CHECK(d.effect == SWOOP_CMD_EFFECT_COMPLETE && d.reason == SWOOP_CMD_REASON_MODEL_DONE);
        CHECK(d.state == SWOOP_CMD_STATE_READY);

        /* The same text as a request is still the local command. */
        CHECK(request(h, text, &d) == SWOOP_CMD_OK);
        CHECK(d.intent == SWOOP_CMD_INTENT_FOCUS_SEARCH);
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PREPARE_DISPATCH && !(d.flags & SWOOP_CMD_FLAG_MODEL_PROPOSED));
        swoop_commands_destroy(h);
    }

    /* A geometry change while PERFORM is outstanding interrupts until the dispatch is reported. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_ACT);
        SwoopCommandDecision d;
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_OK);
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        SwoopCommandFacts facts;
        memset(&facts, 0, sizeof facts);
        facts.element_id = 12;
        facts.observation_sequence = 2;
        facts.geometry_revision = 1;
        facts.bounds = (SwoopCommandRect){200.0, 10.0, 80.0, 22.0};
        facts.role = SWOOP_CMD_ROLE_MENU_BUTTON;
        facts.actions = SWOOP_CMD_ACTIONS_OPEN_MENU;
        facts.flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
        CHECK(swoop_commands_authorize_dispatch(h, d.action_id, d.generation, &facts, NULL, 0, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PERFORM);
        SwoopCommandDecision perform = d;
        CHECK(swoop_commands_update_geometry(h, 2, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_INTERRUPTED && d.reason == SWOOP_CMD_REASON_TARGET_CHANGED);
        CHECK(d.generation > perform.generation && (d.flags & SWOOP_CMD_FLAG_UNCERTAIN_EFFECT));
        CHECK(swoop_commands_resume(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.reason == SWOOP_CMD_REASON_RESUME_NOT_ALLOWED);
        CHECK(swoop_commands_report_dispatch(h, perform.action_id, SWOOP_CMD_DISPATCH_NOT_PERFORMED, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.flags & SWOOP_CMD_FLAG_RESUMABLE);
        CHECK(swoop_commands_resume(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS && d.reason == SWOOP_CMD_REASON_RESUMED);
        swoop_commands_destroy(h);
    }

    /* Stop and an immediate restart keep an outstanding PERFORM: new work waits
     * for its report, stale reports change nothing, and the real report says
     * the effect is uncertain. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_ACT);
        SwoopCommandDecision d;
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_OK);
        CHECK(answer(h, &d) == SWOOP_CMD_OK);
        SwoopCommandFacts facts;
        memset(&facts, 0, sizeof facts);
        facts.element_id = 12;
        facts.observation_sequence = 2;
        facts.geometry_revision = 1;
        facts.bounds = (SwoopCommandRect){200.0, 10.0, 80.0, 22.0};
        facts.role = SWOOP_CMD_ROLE_MENU_BUTTON;
        facts.actions = SWOOP_CMD_ACTIONS_OPEN_MENU;
        facts.flags = SWOOP_CMD_ELEMENT_ENABLED | SWOOP_CMD_ELEMENT_VISIBLE;
        CHECK(swoop_commands_authorize_dispatch(h, d.action_id, d.generation, &facts, NULL, 0, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_PERFORM);
        SwoopCommandDecision perform = d;
        CHECK(swoop_commands_stop(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_ENDED && (d.flags & SWOOP_CMD_FLAG_UNCERTAIN_EFFECT));
        CHECK(d.generation > perform.generation);
        CHECK(swoop_commands_start(h, 2, 42, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_READY && d.reason == SWOOP_CMD_REASON_SESSION_STARTED);
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_ERR_INVALID_STATE);
        CHECK(swoop_commands_begin_listening(h, tick(), &d) == SWOOP_CMD_ERR_INVALID_STATE);
        CHECK(swoop_commands_report_dispatch(h, perform.action_id + 1000, SWOOP_CMD_DISPATCH_SUBMITTED, tick(),
                                             &d) == SWOOP_CMD_OK);
        CHECK(d.reason == SWOOP_CMD_REASON_STALE_RESULT_IGNORED && !(d.flags & SWOOP_CMD_FLAG_UNCERTAIN_EFFECT));
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_ERR_INVALID_STATE);
        CHECK(swoop_commands_report_dispatch(h, perform.action_id, SWOOP_CMD_DISPATCH_SUBMITTED, tick(), &d) ==
              SWOOP_CMD_OK);
        CHECK(d.reason == SWOOP_CMD_REASON_STALE_RESULT_IGNORED && (d.flags & SWOOP_CMD_FLAG_UNCERTAIN_EFFECT));
        CHECK(d.session_id == 2 && d.state == SWOOP_CMD_STATE_READY);
        CHECK(request(h, "click filters", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS);
        swoop_commands_destroy(h);
    }

    /* The idle deadline reached exactly ends the session instead of entering Act. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_GUIDE);
        SwoopCommandDecision d;
        CHECK(swoop_commands_poll(h, tick(), &d) == SWOOP_CMD_OK);
        now_ns = d.deadline_ns;
        CHECK(swoop_commands_set_mode(h, SWOOP_CMD_MODE_ACT, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_ENDED && d.reason == SWOOP_CMD_REASON_IDLE_EXPIRED);
        CHECK(d.mode == SWOOP_CMD_MODE_GUIDE && d.state == SWOOP_CMD_STATE_INACTIVE);
        swoop_commands_destroy(h);
    }

    /* Voice: an explicit release allows the final transcript 5 s later, past the 30 s limit. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_GUIDE);
        SwoopCommandDecision d;
        uint64_t start = tick();
        CHECK(swoop_commands_begin_listening(h, start, &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_LISTENING && d.deadline_ns == start + 30000000000ULL);
        uint64_t release = start + 30000000000ULL - 1;
        CHECK(swoop_commands_release_listening(h, release, &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_LISTENING && d.deadline_ns == release + 5000000000ULL);
        now_ns = release + 5000000000ULL;
        CHECK(swoop_commands_poll(h, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.reason == SWOOP_CMD_REASON_VOICE_FAILED && d.state == SWOOP_CMD_STATE_READY);
        CHECK(d.cleanup & SWOOP_CMD_CLEANUP_CANCEL_AUDIO);
        CHECK(SWOOP_CMD_REASON_VALUE_UNREADABLE == 59);
        swoop_commands_destroy(h);
    }

    /* Voice for a correction: a resumable interrupted task is kept until a transcript starts a new one. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_GUIDE);
        SwoopCommandDecision d;
        CHECK(request(h, "focus search", &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS);
        CHECK(swoop_commands_escape(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_INTERRUPTED && (d.flags & SWOOP_CMD_FLAG_RESUMABLE));
        uint64_t start = tick();
        CHECK(swoop_commands_begin_listening_keeping_task(h, start, &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_LISTENING && d.flags == SWOOP_CMD_FLAG_RESUMABLE);
        now_ns = start + 30000000000ULL;
        CHECK(swoop_commands_poll(h, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.reason == SWOOP_CMD_REASON_VOICE_FAILED && d.state == SWOOP_CMD_STATE_INTERRUPTED);
        CHECK(d.flags == SWOOP_CMD_FLAG_RESUMABLE && (d.cleanup & SWOOP_CMD_CLEANUP_CANCEL_AUDIO));
        CHECK(swoop_commands_resume(h, tick(), &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_QUERY_ELEMENTS && d.reason == SWOOP_CMD_REASON_RESUMED);
        swoop_commands_destroy(h);
    }

    /* Draft edits restart the idle timeout only in READY and never revive an expired session. */
    {
        SwoopCommands *h = started(SWOOP_CMD_MODE_GUIDE);
        SwoopCommandDecision d;
        CHECK(swoop_commands_draft_edited(NULL, tick(), &d) == SWOOP_CMD_ERR_NULL_POINTER);
        uint64_t edit = tick();
        CHECK(swoop_commands_draft_edited(h, edit, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_NONE && d.state == SWOOP_CMD_STATE_READY);
        CHECK(d.deadline_ns == edit + 60000000000ULL);
        uint64_t generation = d.generation;
        now_ns = edit + 60000000000ULL - 1;
        CHECK(swoop_commands_poll(h, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.state == SWOOP_CMD_STATE_READY && d.generation == generation);
        now_ns = edit + 60000000000ULL;
        CHECK(swoop_commands_draft_edited(h, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_ENDED && d.reason == SWOOP_CMD_REASON_IDLE_EXPIRED);
        CHECK(swoop_commands_draft_edited(h, now_ns, &d) == SWOOP_CMD_OK);
        CHECK(d.effect == SWOOP_CMD_EFFECT_NONE && d.state == SWOOP_CMD_STATE_INACTIVE);
        CHECK(d.deadline_ns == SWOOP_CMD_NO_DEADLINE);
        swoop_commands_destroy(h);
    }

    printf("swoop_commands.h ABI check passed\n");
    return 0;
}

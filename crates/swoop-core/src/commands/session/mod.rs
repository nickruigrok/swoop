//! The serialized owner of command decisions for one selected window.

use std::cmp::Reverse;
use std::fmt;

use crate::capabilities::{Capabilities, Capability};
use crate::saturating_u32;

use super::elements::Rect;
use super::elements::{self, Resolution, Snapshot};
use super::grammar::{Direction, Intent, IntentKind};
use super::policy::{self, ActionKind, Consent, Mode, RemoteSelection, Source};
use super::proposal::{ImageInfo, MAX_SUPPLIED_ELEMENTS, Proposal, Purpose};
use super::verify::Facts;
use super::{CommandConfig, CommandError, Decision, Effect, Reason, State, cleanup, flags};

mod consent;
mod dispatch;
mod interruption;
mod lifecycle;
mod planner;
mod remote;
mod requests;
mod voice;

use planner::{choose_local, refusal};

/// Refusal while an authorized primitive's dispatch result is outstanding.
const IN_FLIGHT: &str = "an authorized action's dispatch result is outstanding";
/// Tolerance in points when re-reading a target's bounds before dispatch.
const BOUNDS_TOLERANCE: f64 = 1.0;
/// Largest accepted image dimension in pixels.
const MAX_IMAGE_DIMENSION: u32 = 1 << 16;

/// Keep traversal order for ordinary windows. Under the payload cap, prefer
/// current focus, controls named in the goal and actionable elements over
/// static decoration. A label the goal names as whole words outranks one
/// found only inside a word, and a longer named label a shorter one. Among
/// labels the goal names equally well by their words, one the goal spells
/// out in full, punctuation included, outranks one it does not, and a longer
/// such spelling a shorter one: "C++" before "C" for "show me C++". Ties keep
/// traversal order. Ranking never authorizes or selects an action.
fn supplied_elements(snapshot: &Snapshot, request: &str) -> (Vec<u64>, bool) {
    let mut eligible: Vec<_> = snapshot
        .elements
        .iter()
        .filter(|e| e.is_eligible())
        .collect();
    let truncated = eligible.len() > MAX_SUPPLIED_ELEMENTS;
    if truncated {
        let goal = words(request);
        let goal_text = goal.join(" ");
        let spelled_goal = spelling(request);
        eligible.sort_by_cached_key(|e| {
            let named = e.label.as_deref().map_or((None, None), |label| {
                (
                    name_match(&goal, &goal_text, label),
                    spelled_match(&spelled_goal, label),
                )
            });
            (
                Some(e.id) != snapshot.focused_element_id,
                // A standalone symbol beats a substring of an unrelated word.
                !(named.0.is_some_and(|(whole, _)| whole) || named.1.is_some()),
                Reverse(named),
                e.actions == elements::Actions::NONE,
                e.label.is_none(),
            )
        });
    }
    eligible.truncate(MAX_SUPPLIED_ELEMENTS);
    (eligible.into_iter().map(|e| e.id).collect(), truncated)
}

/// The lowercased runs of letters and digits in `text`, so case,
/// punctuation and spacing never decide whether a label is named.
fn words(text: &str) -> Vec<String> {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(|word| word.chars().flat_map(char::to_lowercase).collect())
        .collect()
}

/// `text` lowercased with each run of whitespace made one space and none at
/// either end. Punctuation and symbols are kept as they are.
fn spelling(text: &str) -> String {
    text.split_whitespace()
        .map(|run| run.chars().flat_map(char::to_lowercase).collect::<String>())
        .collect::<Vec<_>>()
        .join(" ")
}

/// How the goal (as [`words`] and those words joined by spaces) names
/// `label`: whether as a whole run of its words rather than only inside a
/// word, then the label's length in characters. None when it is not named.
fn name_match(goal: &[String], goal_text: &str, label: &str) -> Option<(bool, usize)> {
    let name = words(label);
    if name.is_empty() {
        return None;
    }
    let whole = goal.windows(name.len()).any(|run| run == name.as_slice());
    let name = name.join(" ");
    (whole || goal_text.contains(&name)).then(|| (whole, name.chars().count()))
}

/// The length in characters of `label`'s [`spelling`] when the goal's
/// spelling contains all of it, never only part of a word: a label that
/// starts or ends with a letter or digit must not continue one in the goal.
/// None when the goal does not spell the label out.
fn spelled_match(spelled_goal: &str, label: &str) -> Option<usize> {
    let name = spelling(label);
    let (first, last) = (name.chars().next()?, name.chars().next_back()?);
    // A symbol-only label must stand alone. Sentence punctuation attached
    // to a word is not a request for a control bearing that punctuation.
    if !name.chars().any(char::is_alphanumeric) {
        return spelled_goal
            .split_whitespace()
            .any(|token| token == name)
            .then(|| name.chars().count());
    }
    // Every occurrence, overlapping ones included: an earlier one that
    // continues a word must not hide a later one that does not.
    spelled_goal
        .char_indices()
        .filter(|&(start, _)| spelled_goal[start..].starts_with(&name))
        .any(|(start, _)| {
            let before = spelled_goal[..start].chars().next_back();
            let after = spelled_goal[start + name.len()..].chars().next();
            let continues_before =
                first.is_alphanumeric() && before.is_some_and(char::is_alphanumeric);
            let continues_after =
                last.is_alphanumeric() && after.is_some_and(char::is_alphanumeric);
            !(continues_before || continues_after)
        })
        .then(|| name.chars().count())
}

/// Command decisions for one session owner. Not thread-safe: exactly one
/// serialized caller (on macOS, one Swift actor) may use an instance.
///
/// Every method takes the injected monotonic time, which must never
/// decrease. IDs and generations increase for the lifetime of the instance,
/// so results from an earlier session can never match a later one.
#[derive(Debug, Default)]
pub struct CommandSession {
    config: CommandConfig,
    capabilities: Capabilities,
    remote: RemoteSelection,
    active: Option<Active>,
    generation: u64,
    last_id: u64,
    last_now_ns: u64,
    candidates: Vec<u64>,
    /// The action authorized by the last `Perform` until its dispatch is
    /// reported, whatever happened to its task or session since: a mode,
    /// provider or capability change, `stop` or an immediate `start` never
    /// clear it. New work waits for it.
    in_flight: Option<u64>,
}

#[derive(Debug)]
struct Active {
    session_id: u64,
    target_id: u64,
    mode: Mode,
    state: State,
    consent: Consent,
    geometry_revision: u64,
    idle_since: u64,
    /// The current recording. Meaningful only while the state is Listening.
    voice: Option<Voice>,
    last_intent: IntentKind,
    task: Option<Task>,
    interruption: Option<Interruption>,
}

impl Active {
    /// Listening keeps an interrupted task for a correction (see
    /// [`CommandSession::begin_listening_keeping_task`]).
    fn keeps_task(&self) -> bool {
        self.state == State::Listening && self.task.is_some() && self.interruption.is_some()
    }

    /// Discards the task and any interruption. Returns whether the discarded
    /// work may have had an effect nobody verified: a `Perform` whose report
    /// is outstanding, or a submitted primitive not yet verified.
    fn drop_work(&mut self) -> bool {
        let task = self.task.take().is_some_and(|t| {
            t.uncertain || matches!(t.pending, Pending::Perform { .. } | Pending::Verify { .. })
        });
        let interruption = self.interruption.take().is_some_and(|i| !i.resumable());
        task || interruption
    }
}

/// One push-to-talk recording. While held it is bounded by the recording
/// limit; after an explicit release only by the finalization deadline.
#[derive(Clone, Copy, Debug)]
struct Voice {
    since: u64,
    released_at: Option<u64>,
}

impl Voice {
    /// The instant the draft is discarded. Reaching it exactly is expired.
    fn deadline(&self, config: &CommandConfig) -> u64 {
        match self.released_at {
            Some(released) => released.saturating_add(config.voice_finalization_ns),
            None => self.since.saturating_add(config.max_recording_ns),
        }
    }
}

/// Why an interrupted task may or may not resume.
#[derive(Clone, Copy, Debug)]
struct Interruption {
    /// An authorized primitive whose dispatch result is not yet known.
    outstanding_action: Option<u64>,
    /// A submitted primitive may have completed without verification.
    uncertain: bool,
}

impl Interruption {
    fn resumable(&self) -> bool {
        self.outstanding_action.is_none() && !self.uncertain
    }

    fn flags(&self) -> u32 {
        if self.resumable() {
            flags::RESUMABLE
        } else {
            flags::UNCERTAIN_EFFECT
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Interpretation {
    LocalFirst,
    ModelFirst,
}

/// Debug output omits user text (see the manual `Debug` impl).
struct Task {
    /// The stripped request. Held in memory only until the task ends.
    request: String,
    /// `None` for a request outside the local grammar.
    intent: Option<Intent>,
    interpretation: Interpretation,
    pending: Pending,
    primitives: u32,
    model_requests: u32,
    resolutions: u32,
    active_ns: u64,
    active_since: Option<u64>,
    snapshot: Option<Snapshot>,
    purpose: Purpose,
    supplied: Vec<u64>,
    image: Option<ImageInfo>,
    last_proposal: Option<Proposal>,
    progressed: bool,
    uncertain: bool,
    /// Provenance: an image accompanied one of this task's model requests.
    /// Sticky for the task's lifetime, so whatever the model proposed from
    /// it stays bound to image consent and image support.
    image_sent: bool,
}

#[derive(Clone)]
struct Planned {
    action_id: u64,
    kind: ActionKind,
    element_id: u64,
    direction: Option<Direction>,
    text: Option<String>,
    source: Source,
    geometry_revision: u64,
    bounds: Rect,
    role: elements::Role,
    /// Keyboard focus the plan was resolved under: the snapshot's focus, or
    /// the target itself after a verified focus step. Facts read for approval
    /// and dispatch must report exactly this focus.
    focus: Option<u64>,
}

#[derive(Debug)]
enum Pending {
    None,
    Query {
        request_id: u64,
    },
    Facts {
        request_id: u64,
        action: Planned,
    },
    ActionApproval {
        approval_id: u64,
        deadline: u64,
        action: Planned,
        facts: Facts,
    },
    Dispatch {
        action: Planned,
        approved: Option<Facts>,
    },
    Perform {
        action: Planned,
        before: Facts,
    },
    Verify {
        action: Planned,
        before: Facts,
        deadline: u64,
        requery_at: u64,
    },
    Payload {
        request_id: u64,
        include_image: bool,
    },
    PayloadApproval {
        approval_id: u64,
        deadline: u64,
        request_id: u64,
        digest: u64,
    },
    Provider {
        request_id: u64,
        deadline: u64,
    },
}

impl Pending {
    /// Work addressed to the provider itself: a payload, its approval or a
    /// request in flight. Model work goes on past it (see
    /// [`Task::model_driven`]).
    fn is_remote(&self) -> bool {
        matches!(
            self,
            Self::Payload { .. } | Self::PayloadApproval { .. } | Self::Provider { .. }
        )
    }

    /// The planned primitive this step is about, if any.
    fn action(&self) -> Option<&Planned> {
        match self {
            Self::Facts { action, .. }
            | Self::ActionApproval { action, .. }
            | Self::Dispatch { action, .. }
            | Self::Perform { action, .. }
            | Self::Verify { action, .. } => Some(action),
            Self::None
            | Self::Query { .. }
            | Self::Payload { .. }
            | Self::PayloadApproval { .. }
            | Self::Provider { .. } => None,
        }
    }
}

// User text never appears in debug output, which may reach logs.
impl fmt::Debug for Task {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Task")
            .field("request_len", &self.request.len())
            .field("intent", &self.intent.as_ref().map(Intent::kind))
            .field("interpretation", &self.interpretation)
            .field("pending", &self.pending)
            .field("primitives", &self.primitives)
            .field("model_requests", &self.model_requests)
            .field("resolutions", &self.resolutions)
            .field("active_ns", &self.active_ns)
            .field("purpose", &self.purpose)
            .field("supplied", &self.supplied.len())
            .field("uncertain", &self.uncertain)
            .field("image_sent", &self.image_sent)
            .finish_non_exhaustive()
    }
}

impl fmt::Debug for Planned {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Planned")
            .field("action_id", &self.action_id)
            .field("kind", &self.kind)
            .field("element_id", &self.element_id)
            .field("direction", &self.direction)
            .field("text_len", &self.text.as_ref().map(String::len))
            .field("source", &self.source)
            .field("geometry_revision", &self.geometry_revision)
            .field("focus", &self.focus)
            .finish_non_exhaustive()
    }
}

/// What the planner chose for a resolved snapshot or proposal.
enum Step {
    Highlight {
        element_id: u64,
        reason: Reason,
        model: bool,
        /// The scroll direction a Guide highlight stands in for.
        direction: Option<Direction>,
    },
    Act(ActionStep),
    Resolved(Resolution),
    Finish(Effect, Reason, Option<Capability>),
    Remote(Purpose),
    /// Offer opted-in visual guidance, otherwise explain `reason`.
    VisualFallback(Reason, Option<Capability>),
}

/// A primitive chosen for an element, before it is bound to the snapshot.
struct ActionStep {
    kind: ActionKind,
    element_id: u64,
    direction: Option<Direction>,
    text: Option<String>,
    source: Source,
}

impl Task {
    /// Whether outstanding remote work carries, or is about to carry, an image.
    fn image_work(&self) -> bool {
        match self.pending {
            Pending::Payload { include_image, .. } => include_image,
            Pending::PayloadApproval { .. } => true,
            Pending::Provider { .. } => self.image.is_some(),
            _ => false,
        }
    }

    /// Provenance: whether model output steers, or is about to steer, this
    /// task. True for the open path (only a model plans it), once any request
    /// was transmitted, while remote work is pending, and for a model-proposed
    /// primitive at any step: facts, approval, dispatch, perform or
    /// verification, and through an interruption (the task keeps its
    /// request count). A recognized local request that never consulted a
    /// model is local-only and is never cancelled for remote reasons.
    fn model_driven(&self) -> bool {
        self.intent.is_none()
            || self.model_requests > 0
            || self.pending.is_remote()
            || self
                .pending
                .action()
                .is_some_and(|a| a.source == Source::Model)
    }

    fn new(
        request: String,
        intent: Option<Intent>,
        interpretation: Interpretation,
        now: u64,
    ) -> Self {
        Self {
            request,
            intent,
            interpretation,
            pending: Pending::None,
            primitives: 0,
            model_requests: 0,
            resolutions: 0,
            active_ns: 0,
            active_since: Some(now),
            snapshot: None,
            purpose: Purpose::Open,
            supplied: Vec::new(),
            image: None,
            last_proposal: None,
            progressed: false,
            uncertain: false,
            image_sent: false,
        }
    }

    fn charge(&mut self, now: u64) {
        if let Some(since) = self.active_since {
            self.active_ns = self.active_ns.saturating_add(now.saturating_sub(since));
            self.active_since = Some(now);
        }
    }

    fn pause(&mut self, now: u64) {
        self.charge(now);
        self.active_since = None;
    }

    fn unpause(&mut self, now: u64) {
        if self.active_since.is_none() {
            self.active_since = Some(now);
        }
    }

    /// Discards everything observed or derived for the target: the element
    /// snapshot (labels, roles, bounds, focus and its geometry revision), the
    /// elements supplied to the model, the image and the last proposal. Only
    /// the request, its intent and the budgets survive. A resumed task then
    /// resolves from fresh observation alone: when semantic access is gone,
    /// nothing enumerated before the interruption can reach a payload,
    /// a proposal check or a plan.
    fn forget_observation(&mut self) {
        self.snapshot = None;
        self.supplied = Vec::new();
        self.image = None;
        self.last_proposal = None;
        self.purpose = Purpose::Open;
        self.progressed = false;
    }
}

impl CommandSession {
    /// Creates a session owner with validated timeouts and budgets.
    ///
    /// # Errors
    ///
    /// [`CommandError::InvalidArgument`] if `config` is out of range.
    pub fn new(config: CommandConfig) -> Result<Self, CommandError> {
        config.validate()?;
        Ok(Self {
            config,
            ..Self::default()
        })
    }

    // ----- Queries -------------------------------------------------------

    #[must_use]
    pub fn state(&self) -> State {
        self.active.as_ref().map_or(State::Inactive, |a| a.state)
    }

    #[must_use]
    pub fn mode(&self) -> Mode {
        self.active.as_ref().map_or(Mode::Guide, |a| a.mode)
    }

    #[must_use]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    #[must_use]
    pub fn session_id(&self) -> Option<u64> {
        self.active.as_ref().map(|a| a.session_id)
    }

    #[must_use]
    pub fn target_id(&self) -> Option<u64> {
        self.active.as_ref().map(|a| a.target_id)
    }

    #[must_use]
    pub fn capabilities(&self) -> Capabilities {
        self.capabilities
    }

    #[must_use]
    pub fn consent(&self) -> Consent {
        self.active
            .as_ref()
            .map_or(Consent::default(), |a| a.consent)
    }

    /// Element IDs for the latest `Clarify`/`Explain` (matches) or
    /// `PreparePayload` (elements to describe, reference `n` = index `n - 1`).
    #[must_use]
    pub fn candidates(&self) -> &[u64] {
        &self.candidates
    }

    /// The user text bound to `id`: the request for a payload `request_id` or
    /// its approval, the literal for an insertion's request, approval or action
    /// ID, and the field contents a confirm-field approval would submit (its
    /// approval ID only; read from a non-secure field for display in the prompt).
    #[must_use]
    pub fn text_for(&self, id: u64) -> Option<&str> {
        if id == 0 {
            return None;
        }
        let task = self.task()?;
        let request = Some(task.request.as_str());
        match &task.pending {
            Pending::Payload { request_id, .. } | Pending::Provider { request_id, .. } => {
                request.filter(|_| *request_id == id)
            }
            Pending::PayloadApproval {
                approval_id,
                request_id,
                ..
            } => request.filter(|_| *approval_id == id || *request_id == id),
            Pending::Facts { request_id, action } => {
                literal(action).filter(|_| *request_id == id || action.action_id == id)
            }
            Pending::ActionApproval {
                approval_id,
                action,
                facts,
                ..
            } if action.kind == ActionKind::ConfirmField => {
                facts.value.as_deref().filter(|_| *approval_id == id)
            }
            Pending::ActionApproval {
                approval_id,
                action,
                ..
            } => literal(action).filter(|_| *approval_id == id || action.action_id == id),
            Pending::Dispatch { action, .. }
            | Pending::Perform { action, .. }
            | Pending::Verify { action, .. } => literal(action).filter(|_| action.action_id == id),
            Pending::None | Pending::Query { .. } => None,
        }
    }

    // ----- Internals ------------------------------------------------------------

    fn tick(&mut self, now: u64) -> Result<(), CommandError> {
        if now < self.last_now_ns {
            return Err(CommandError::InvalidArgument(
                "monotonic time moved backwards",
            ));
        }
        self.last_now_ns = now;
        Ok(())
    }

    fn active_mut(&mut self) -> Result<&mut Active, CommandError> {
        self.active
            .as_mut()
            .ok_or(CommandError::InvalidState("no active session"))
    }

    fn task(&self) -> Option<&Task> {
        self.active.as_ref()?.task.as_ref()
    }

    fn task_mut(&mut self) -> Option<&mut Task> {
        task_mut(&mut self.active)
    }

    fn set_state(&mut self, state: State) {
        if let Some(active) = self.active.as_mut() {
            active.state = state;
        }
    }

    fn next_deadline(&self) -> Option<u64> {
        let active = self.active.as_ref()?;
        match active.state {
            State::Inactive => None,
            State::Listening => active.voice.map(|v| v.deadline(&self.config)),
            State::Ready | State::Interrupted => Some(
                active
                    .idle_since
                    .saturating_add(self.config.idle_timeout_ns),
            ),
            _ => {
                let task = active.task.as_ref()?;
                let pending = match task.pending {
                    Pending::ActionApproval { deadline, .. }
                    | Pending::PayloadApproval { deadline, .. }
                    | Pending::Provider { deadline, .. } => Some(deadline),
                    Pending::Verify {
                        deadline,
                        requery_at,
                        ..
                    } => Some(deadline.min(requery_at)),
                    _ => None,
                };
                let budget = task.active_since.map(|since| {
                    since.saturating_add(self.config.task_budget_ns.saturating_sub(task.active_ns))
                });
                match (pending, budget) {
                    (Some(a), Some(b)) => Some(a.min(b)),
                    (a, b) => a.or(b),
                }
            }
        }
    }

    fn decision(&self, effect: Effect, reason: Reason) -> Decision {
        let active = self.active.as_ref();
        Decision {
            effect,
            reason,
            state: active.map_or(State::Inactive, |a| a.state),
            mode: active.map_or(Mode::Guide, |a| a.mode),
            session_id: active.map_or(0, |a| a.session_id),
            generation: self.generation,
            request_id: 0,
            action_id: 0,
            approval_id: 0,
            element_id: 0,
            geometry_revision: 0,
            deadline_ns: self.next_deadline(),
            bounds: None,
            intent: active.map_or(IntentKind::None, |a| a.last_intent),
            action: None,
            direction: None,
            cleanup: 0,
            flags: if active.is_some_and(Active::keeps_task) {
                flags::RESUMABLE
            } else {
                0
            },
            candidate_count: 0,
            text_length: 0,
            capability: None,
        }
    }

    fn stale(&self) -> Decision {
        self.decision(Effect::None, Reason::StaleResultIgnored)
    }

    /// Ends the active task and returns to Ready.
    ///
    /// Ending with a `Perform` outstanding (a timeout or loss) invalidates the
    /// generation so the dispatcher's check refuses it; `in_flight` keeps new
    /// work waiting for its report. A primitive that may have run unverified
    /// is reported with `UNCERTAIN_EFFECT`. Candidates from earlier steps are
    /// released (`Step::Resolved` sets its own afterwards).
    fn finish(&mut self, now: u64, effect: Effect, reason: Reason) -> Decision {
        let mut outstanding = false;
        let mut uncertain = false;
        if let Some(active) = self.active.as_mut() {
            if let Some(task) = active.task.take() {
                outstanding = matches!(task.pending, Pending::Perform { .. });
                uncertain = outstanding || task.uncertain;
            }
            active.interruption = None;
            active.state = State::Ready;
            active.idle_since = now;
        }
        if outstanding {
            self.generation += 1;
        }
        self.candidates.clear();
        let mut d = self.decision(effect, reason);
        d.cleanup = cleanup::CANCEL_PROVIDER | cleanup::DISCARD_PAYLOAD | cleanup::DISCARD_APPROVAL;
        if !matches!(effect, Effect::Highlight | Effect::Clarify) {
            d.cleanup |= cleanup::HIDE_HIGHLIGHT;
        }
        // A boundary is conclusive evidence that nothing changed.
        if uncertain && reason != Reason::Boundary {
            d.flags |= flags::UNCERTAIN_EFFECT;
        }
        d
    }

    /// Cancels the task after malformed adapter data and reports the error.
    fn abort(&mut self, now: u64, what: &'static str) -> CommandError {
        self.finish(now, Effect::Explain, Reason::None);
        CommandError::InvalidArgument(what)
    }

    /// Ends the session. A `Perform` outstanding in it stays `in_flight`, so
    /// a new session's requests wait for its report; the new generation makes
    /// the dispatcher's check refuse it. Work that may have taken effect
    /// unverified is reported with `UNCERTAIN_EFFECT`.
    fn end_session(&mut self, reason: Reason) -> Decision {
        let (session_id, uncertain) = match self.active.take() {
            Some(mut active) => (active.session_id, active.drop_work()),
            None => (0, false),
        };
        self.generation += 1;
        self.candidates.clear();
        let mut d = self.decision(Effect::Ended, reason);
        d.session_id = session_id;
        d.cleanup = cleanup::ALL;
        if uncertain {
            d.flags |= flags::UNCERTAIN_EFFECT;
        }
        d
    }

    /// Ends the draft. A task kept for it is Interrupted again, exactly as
    /// resumable as before listening began.
    fn stop_listening(&mut self, now: u64, reason: Reason) -> Decision {
        match self.active.as_mut() {
            Some(active) if active.state == State::Listening => {
                let kept = active.keeps_task().then_some(active.interruption).flatten();
                active.state = if kept.is_some() {
                    State::Interrupted
                } else {
                    State::Ready
                };
                active.voice = None;
                active.idle_since = now;
                let mut d = self.decision(Effect::None, reason);
                d.cleanup = cleanup::CANCEL_AUDIO;
                if let Some(interruption) = kept {
                    d.flags |= interruption.flags();
                }
                d
            }
            _ => self.decision(Effect::None, Reason::None),
        }
    }

    fn interrupt(&mut self, now: u64) -> Decision {
        let Some(active) = self.active.as_mut() else {
            return self.decision(Effect::None, Reason::None);
        };
        let interruption = match active.task.as_mut() {
            Some(task) => {
                task.pause(now);
                let outstanding_action = match &task.pending {
                    Pending::Perform { action, .. } => Some(action.action_id),
                    _ => None,
                };
                let uncertain = task.uncertain || matches!(task.pending, Pending::Verify { .. });
                task.pending = Pending::None;
                Interruption {
                    outstanding_action,
                    uncertain,
                }
            }
            None => Interruption {
                outstanding_action: None,
                uncertain: false,
            },
        };
        active.interruption = Some(interruption);
        active.state = State::Interrupted;
        active.idle_since = now;
        self.generation += 1;
        // The payload is discarded (`cleanup::TASK`), so the elements it
        // described are no longer anyone's candidates.
        self.candidates.clear();
        let mut d = self.decision(Effect::Interrupted, Reason::Interrupted);
        d.flags = interruption.flags();
        d.cleanup = cleanup::TASK;
        d
    }

    /// Terminal expirations, in priority order. Verification re-queries are
    /// handled by `poll` only.
    fn expire(&mut self, now: u64) -> Option<Decision> {
        let config = self.config;
        let active = self.active.as_mut()?;
        match active.state {
            State::Listening => {
                let voice = active.voice?;
                if now >= voice.deadline(&config) {
                    return Some(self.stop_listening(now, Reason::VoiceFailed));
                }
                return None;
            }
            State::Ready | State::Interrupted => {
                if now >= active.idle_since.saturating_add(config.idle_timeout_ns) {
                    return Some(self.end_session(Reason::IdleExpired));
                }
                return None;
            }
            _ => {}
        }
        let task = active.task.as_mut()?;
        let expired = match task.pending {
            Pending::ActionApproval { deadline, .. }
            | Pending::PayloadApproval { deadline, .. }
                if now >= deadline =>
            {
                Some((Effect::Explain, Reason::ApprovalExpired))
            }
            Pending::Verify { deadline, .. } if now >= deadline => {
                Some((Effect::Complete, Reason::Unverified))
            }
            Pending::Provider { deadline, .. } if now >= deadline => {
                Some((Effect::Explain, Reason::ProviderTimeout))
            }
            _ => None,
        };
        if let Some((effect, reason)) = expired {
            return Some(self.finish(now, effect, reason));
        }
        task.charge(now);
        if task.active_ns >= config.task_budget_ns {
            return Some(self.finish(now, Effect::Explain, Reason::ExecutionTimeout));
        }
        None
    }

    /// Starts (or restarts) resolution of the current task.
    fn begin_resolution(&mut self, now: u64, reason: Reason) -> Decision {
        let max_resolutions = self.config.max_resolutions;
        let semantic = self
            .capabilities
            .get(Capability::SemanticAccess)
            .is_available();
        let remote_ready = self.remote_ready();
        let Some(task) = task_mut(&mut self.active) else {
            return self.decision(Effect::None, Reason::None);
        };
        let open = task.intent.is_none();
        if open && !remote_ready {
            return self.finish(now, Effect::Explain, Reason::Unrecognized);
        }
        if task.resolutions >= max_resolutions {
            return self.finish(now, Effect::Explain, Reason::BudgetExhausted);
        }
        if !semantic {
            let missing = Some(Capability::SemanticAccess);
            // Only the documented find request may fall back to pixels. A
            // recognized request (above all a mutation such as `type ...`) is
            // answered locally and its text never leaves the device.
            let step = match task.intent {
                None => Step::Remote(Purpose::Open),
                Some(Intent::FindSettings) => {
                    Step::VisualFallback(Reason::MissingCapability, missing)
                }
                Some(_) => Step::Finish(Effect::Explain, Reason::MissingCapability, missing),
            };
            return self.apply(step, now);
        }
        let request_id = next_id(&mut self.last_id);
        task.resolutions += 1;
        task.pending = Pending::Query { request_id };
        self.set_state(State::Resolving);
        let mut d = self.decision(Effect::QueryElements, reason);
        d.request_id = request_id;
        d
    }

    fn re_resolve(&mut self, now: u64) -> Decision {
        let mut d = self.begin_resolution(now, Reason::TargetChanged);
        if d.effect == Effect::QueryElements {
            d.cleanup |= cleanup::HIDE_HIGHLIGHT | cleanup::DISCARD_APPROVAL;
        }
        d
    }

    fn refuse(&mut self, now: u64, reason: Reason, retry: bool) -> Decision {
        if retry {
            self.re_resolve(now)
        } else {
            self.finish(now, Effect::Explain, reason)
        }
    }

    fn remote_ready(&self) -> bool {
        let consent = self.consent();
        policy::remote_ready(&self.capabilities, &self.remote, consent)
    }

    /// Chooses the next step for the current task's local intent and snapshot.
    fn choose(&self) -> Step {
        let Some(active) = self.active.as_ref() else {
            return Step::Finish(Effect::None, Reason::None, None);
        };
        let Some(task) = active.task.as_ref() else {
            return Step::Finish(Effect::None, Reason::None, None);
        };
        let (Some(intent), Some(snapshot)) = (task.intent.as_ref(), task.snapshot.as_ref()) else {
            return Step::Remote(Purpose::Open);
        };
        choose_local(intent, snapshot, active.mode == Mode::Act)
    }

    fn apply(&mut self, step: Step, now: u64) -> Decision {
        match step {
            Step::Highlight {
                element_id,
                reason,
                model,
                direction,
            } => {
                let mut d = self.highlight(now, element_id, reason, model);
                d.direction = direction;
                d
            }
            Step::Act(step) => {
                let focus = self
                    .task()
                    .and_then(|t| t.snapshot.as_ref())
                    .and_then(|s| s.focused_element_id);
                self.plan_action(now, step, focus, Reason::None)
            }
            Step::Resolved(resolution) => {
                let (effect, reason, ids) = match resolution {
                    Resolution::Ambiguous(ids) => (Effect::Clarify, Reason::Ambiguous, ids),
                    Resolution::Incomplete(ids) => {
                        (Effect::Clarify, Reason::IncompleteEnumeration, ids)
                    }
                    Resolution::Unavailable(ids) => {
                        (Effect::Explain, Reason::TargetUnavailable, ids)
                    }
                    Resolution::NotFound | Resolution::Unique(_) => {
                        (Effect::Explain, Reason::NotFound, Vec::new())
                    }
                };
                let mut d = self.finish(now, effect, reason);
                d.candidate_count = saturating_u32(ids.len());
                self.candidates = ids;
                d
            }
            Step::Finish(effect, reason, capability) => {
                let mut d = self.finish(now, effect, reason);
                d.capability = capability;
                d
            }
            Step::Remote(purpose) => self.prepare_payload(now, purpose, Reason::Unrecognized, None),
            Step::VisualFallback(reason, capability) => {
                if policy::images_allowed(&self.capabilities, &self.remote, self.consent()) {
                    self.prepare_payload(now, Purpose::VisualGuide, reason, capability)
                } else {
                    let mut d = self.finish(now, Effect::Explain, reason);
                    d.capability = capability;
                    d
                }
            }
        }
    }

    fn highlight(&mut self, now: u64, element_id: u64, reason: Reason, model: bool) -> Decision {
        let target = self.task().and_then(|t| {
            let snapshot = t.snapshot.as_ref()?;
            Some((snapshot.get(element_id)?.bounds, snapshot.geometry_revision))
        });
        let overlay = self
            .capabilities
            .get(Capability::OverlayPositioning)
            .is_available();
        let mut d = self.finish(now, Effect::Highlight, reason);
        d.element_id = element_id;
        if let Some((bounds, geometry_revision)) = target {
            d.bounds = Some(bounds);
            d.geometry_revision = geometry_revision;
        }
        if !overlay {
            d.flags |= flags::NO_OVERLAY;
        }
        if model {
            d.flags |= flags::MODEL_PROPOSED;
        }
        d
    }

    /// Ends the task with a model-proposed highlight in image pixels.
    fn highlight_image(&mut self, now: u64, bounds: Rect, geometry_revision: u64) -> Decision {
        let overlay = self
            .capabilities
            .get(Capability::OverlayPositioning)
            .is_available();
        let mut d = self.finish(now, Effect::Highlight, Reason::VisualGuidance);
        d.bounds = Some(bounds);
        d.geometry_revision = geometry_revision;
        d.flags |= flags::IMAGE_PIXELS | flags::MODEL_PROPOSED;
        if !overlay {
            d.flags |= flags::NO_OVERLAY;
        }
        d
    }

    /// Binds `step` to the task's snapshot under keyboard `focus` and asks
    /// for facts before an approval, or for dispatch.
    fn plan_action(
        &mut self,
        now: u64,
        step: ActionStep,
        focus: Option<u64>,
        reason: Reason,
    ) -> Decision {
        let max_primitives = self.config.max_primitives;
        let Some(task) = task_mut(&mut self.active) else {
            return self.decision(Effect::None, Reason::None);
        };
        if task.primitives >= max_primitives {
            return self.finish(now, Effect::Explain, Reason::BudgetExhausted);
        }
        let Some((bounds, role, geometry_revision)) = task.snapshot.as_ref().and_then(|s| {
            let element = s.get(step.element_id)?;
            Some((element.bounds, element.role, s.geometry_revision))
        }) else {
            return self.finish(now, Effect::Explain, Reason::NotFound);
        };
        let action = Planned {
            action_id: next_id(&mut self.last_id),
            kind: step.kind,
            element_id: step.element_id,
            direction: step.direction,
            text: step.text,
            source: step.source,
            geometry_revision,
            bounds,
            role,
            focus,
        };
        if policy::requires_approval(action.kind, action.source) {
            let request_id = next_id(&mut self.last_id);
            task.pending = Pending::Facts {
                request_id,
                action: action.clone(),
            };
            self.set_state(State::Resolving);
            let mut d = self.decision(Effect::ReadFacts, reason);
            d.request_id = request_id;
            describe_action(&mut d, &action);
            d
        } else {
            task.pending = Pending::Dispatch {
                action: action.clone(),
                approved: None,
            };
            self.set_state(State::Executing);
            let mut d = self.decision(Effect::PrepareDispatch, reason);
            describe_action(&mut d, &action);
            d
        }
    }

    fn step_done(&mut self, now: u64, action: &Planned) -> Decision {
        let max_model_requests = self.config.max_model_requests;
        let Some(task) = self.task_mut() else {
            return self.decision(Effect::None, Reason::None);
        };
        task.uncertain = false;
        task.progressed = true;
        task.pending = Pending::None;
        // A submission is final: the task ends here, so no later step (and no
        // further model round) can submit again or act on what it caused.
        if action.kind == ActionKind::ConfirmField {
            return self.finish(now, Effect::Complete, Reason::Verified);
        }
        match &task.intent {
            Some(Intent::FindSearchAndType(text)) if action.kind == ActionKind::Focus => {
                let text = text.clone();
                // The deliberate transition: verification proved focus moved
                // to the field, so the insertion expects it there, not where
                // the (older) snapshot saw it.
                let step = ActionStep {
                    kind: ActionKind::InsertText,
                    element_id: action.element_id,
                    direction: None,
                    text: Some(text),
                    source: Source::Local,
                };
                self.plan_action(now, step, Some(action.element_id), Reason::StepVerified)
            }
            None if task.model_requests < max_model_requests => {
                self.begin_resolution(now, Reason::StepVerified)
            }
            None => self.finish(now, Effect::Complete, Reason::BudgetExhausted),
            Some(_) => self.finish(now, Effect::Complete, Reason::Verified),
        }
    }

    fn prepare_payload(
        &mut self,
        now: u64,
        purpose: Purpose,
        fallback: Reason,
        capability: Option<Capability>,
    ) -> Decision {
        let max_model_requests = self.config.max_model_requests;
        let images = policy::images_allowed(&self.capabilities, &self.remote, self.consent());
        let remote_ready = self.remote_ready();
        let Some(task) = task_mut(&mut self.active) else {
            return self.decision(Effect::None, Reason::None);
        };
        let explain = |s: &mut Self, reason: Reason, capability: Option<Capability>| {
            let mut d = s.finish(now, Effect::Explain, reason);
            d.capability = capability;
            d
        };
        if !remote_ready {
            return explain(self, fallback, capability);
        }
        if task.model_requests >= max_model_requests {
            return explain(self, Reason::BudgetExhausted, None);
        }
        let incomplete = task.snapshot.as_ref().is_none_or(|s| !s.complete);
        // A goal's every step re-plans from a fresh observation, so with the
        // image opt-in each payload asks for a newly captured image: the one
        // from an earlier step (`task.image`, cleared below) is never reused.
        let include_image = images
            && (purpose == Purpose::VisualGuide
                || incomplete
                || task.interpretation == Interpretation::ModelFirst);
        if purpose == Purpose::VisualGuide && !include_image {
            return explain(self, fallback, capability);
        }
        let (supplied, truncated) = task
            .snapshot
            .as_ref()
            .map(|snapshot| supplied_elements(snapshot, &task.request))
            .unwrap_or_default();
        let request_id = next_id(&mut self.last_id);
        task.purpose = purpose;
        task.image = None;
        task.supplied.clone_from(&supplied);
        task.pending = Pending::Payload {
            request_id,
            include_image,
        };
        let text_length = saturating_u32(task.request.len());
        self.candidates = supplied;
        self.set_state(State::Resolving);
        let reason = if purpose == Purpose::VisualGuide {
            Reason::VisualGuidance
        } else {
            Reason::None
        };
        let mut d = self.decision(Effect::PreparePayload, reason);
        d.request_id = request_id;
        d.candidate_count = saturating_u32(self.candidates.len());
        d.text_length = text_length;
        if incomplete || truncated {
            d.flags |= flags::PARTIAL_ELEMENTS;
        }
        if include_image {
            d.flags |= flags::INCLUDE_IMAGE;
        }
        d
    }

    /// Why an image may not be prepared or sent now, if it may not.
    fn image_refusal(&self) -> Option<(Reason, Option<Capability>)> {
        if !self.remote_ready() {
            Some((Reason::RemoteUnavailable, None))
        } else if !self.capabilities.can_capture() {
            Some((Reason::MissingCapability, Some(Capability::VisualCapture)))
        } else if !self.remote.supports_images {
            Some((Reason::ProviderChanged, None))
        } else if !self.consent().images {
            Some((Reason::ConsentChanged, None))
        } else {
            None
        }
    }

    /// The last check before bytes leave: the selection, capabilities and
    /// consent are re-read now, not trusted from when the payload was prepared.
    fn transmit(&mut self, request_id: u64, now: u64) -> Decision {
        let provider_ns = self.config.provider_timeout_ns;
        let remote_ready = self.remote_ready();
        let image_refusal = self.image_refusal();
        let Some(task) = task_mut(&mut self.active) else {
            return self.decision(Effect::None, Reason::None);
        };
        let refusal = if !remote_ready {
            Some((Reason::RemoteUnavailable, None))
        } else if task.image.is_some() {
            image_refusal
        } else {
            None
        };
        if let Some((reason, capability)) = refusal {
            let mut d = self.finish(now, Effect::Explain, reason);
            d.capability = capability;
            return d;
        }
        task.model_requests += 1;
        task.image_sent |= task.image.is_some();
        task.pending = Pending::Provider {
            request_id,
            deadline: now.saturating_add(provider_ns),
        };
        let with_image = task.image.is_some();
        let text_length = saturating_u32(task.request.len());
        self.set_state(State::Resolving);
        let mut d = self.decision(Effect::Transmit, Reason::None);
        d.request_id = request_id;
        d.text_length = text_length;
        d.candidate_count = saturating_u32(self.candidates.len());
        if with_image {
            d.flags |= flags::INCLUDE_IMAGE;
        }
        d
    }

    /// Why the current model-driven task may not go on, if it may not: text
    /// consent, credentials or the provider are gone, or an image steered it
    /// and image support or image consent is gone. `None` without a task or
    /// for a local-only task. Re-read at every step that would act on model
    /// output, not trusted from when the model answered.
    fn model_refusal(&self) -> Option<(Reason, Option<Capability>)> {
        let task = self.task().filter(|t| t.model_driven())?;
        let consent = self.consent();
        if !consent.text {
            Some((Reason::ConsentChanged, None))
        } else if !self
            .capabilities
            .get(Capability::CredentialStorage)
            .is_available()
        {
            Some((
                Reason::RemoteUnavailable,
                Some(Capability::CredentialStorage),
            ))
        } else if !self.remote_ready() {
            Some((Reason::RemoteUnavailable, None))
        } else if task.image_sent && !self.remote.supports_images {
            Some((Reason::ProviderChanged, None))
        } else if task.image_sent && !consent.images {
            Some((Reason::ConsentChanged, None))
        } else {
            None
        }
    }

    /// Ends the current task because the authority behind its model work was
    /// withdrawn. Pending facts, approvals and dispatches are discarded under
    /// a new generation, so no approval, `PrepareDispatch` or `Perform`
    /// issued for them is honoured. A `Perform` outstanding stays
    /// `in_flight` until reported, and anything that may have taken effect
    /// unverified (an outstanding or submitted primitive, here or in an
    /// interruption) is reported with `UNCERTAIN_EFFECT`.
    fn cancel_model_work(
        &mut self,
        now: u64,
        reason: Reason,
        capability: Option<Capability>,
    ) -> Decision {
        let before = self.generation;
        let interrupted = self
            .active
            .as_ref()
            .is_some_and(|a| a.interruption.is_some());
        let mut d = if interrupted {
            let mut uncertain = false;
            // A task kept while listening ends; the draft goes on.
            let mut listening = false;
            if let Some(active) = self.active.as_mut() {
                uncertain = active.drop_work();
                listening = active.state == State::Listening;
                if !listening {
                    active.state = State::Ready;
                    active.idle_since = now;
                }
            }
            self.candidates.clear();
            let effect = if listening {
                Effect::None
            } else {
                Effect::Explain
            };
            let mut d = self.decision(effect, reason);
            d.cleanup = cleanup::TASK;
            if uncertain {
                d.flags |= flags::UNCERTAIN_EFFECT;
            }
            d
        } else {
            self.finish(now, Effect::Explain, reason)
        };
        if self.generation == before {
            self.generation += 1;
        }
        d.generation = self.generation;
        d.capability = capability;
        d
    }
}

/// Folds the outcome of a deadline reached at the instant of a settings
/// change (`set_mode`, `set_remote`, `set_consent`, `set_capabilities`) into
/// that change's decision, so neither is lost. When the change itself had
/// nothing to report, the expiry is the decision, with the current state.
fn after_expiry(expired: Option<Decision>, d: Decision) -> Decision {
    let Some(mut e) = expired else {
        return d;
    };
    if d.effect == Effect::None && d.reason == Reason::None {
        e.state = d.state;
        e.mode = d.mode;
        e.generation = d.generation;
        e.deadline_ns = d.deadline_ns;
        e.cleanup |= d.cleanup;
        e.flags |= d.flags;
        return e;
    }
    let mut d = d;
    d.cleanup |= e.cleanup;
    d.flags |= e.flags & flags::UNCERTAIN_EFFECT;
    // Voice expiry can restore a paused task. Report Resume only if the
    // settings change left that interruption in place.
    if d.state == State::Interrupted {
        d.flags |= e.flags & flags::RESUMABLE;
    }
    d
}

fn describe_action(d: &mut Decision, action: &Planned) {
    d.action_id = action.action_id;
    d.element_id = action.element_id;
    d.action = Some(action.kind);
    d.direction = action.direction;
    d.bounds = Some(action.bounds);
    d.geometry_revision = action.geometry_revision;
    d.text_length = text_len(action.text.as_deref());
    if action.source == Source::Model {
        d.flags |= flags::MODEL_PROPOSED;
    }
}

fn literal(action: &Planned) -> Option<&str> {
    action.text.as_deref()
}

fn text_len(text: Option<&str>) -> u32 {
    text.map_or(0, |t| saturating_u32(t.len()))
}

/// The active session's task. Borrows only `active`, so the session's other
/// fields stay usable alongside it.
fn task_mut(active: &mut Option<Active>) -> Option<&mut Task> {
    active.as_mut()?.task.as_mut()
}

/// Allocates the next ID. IDs increase for the lifetime of the instance.
fn next_id(last_id: &mut u64) -> u64 {
    *last_id += 1;
    *last_id
}

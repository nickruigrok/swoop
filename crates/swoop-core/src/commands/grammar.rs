//! The v1 local English grammar.
//!
//! Matching rules:
//! * Outer whitespace is stripped before matching. Runs of whitespace between
//!   command words are collapsed. Command words compare ASCII
//!   case-insensitively, so look-alike non-ASCII letters never match.
//! * The entire request must match one pattern. There is no prefix, fuzzy or
//!   partial match and no punctuation stripping.
//! * The literal after `type` (including compound search requests) is the rest
//!   of the stripped request after the whitespace delimiter, preserved byte
//!   for byte. It can contain anything a user can say, including words such as
//!   "and click Delete": it is data, never a second command or a shortcut.
//! * A malformed literal (empty, control characters, line breaks,
//!   bidirectional overrides or more than [`MAX_LITERAL_BYTES`]) is rejected
//!   locally. It is never truncated or repaired.

/// Largest accepted literal payload in UTF-8 bytes.
pub const MAX_LITERAL_BYTES: usize = 4096;
/// Largest accepted request in UTF-8 bytes, before stripping whitespace.
pub const MAX_REQUEST_BYTES: usize = 8192;
/// Largest accepted `click` label in UTF-8 bytes after normalization.
pub const MAX_LABEL_BYTES: usize = 256;

/// A scroll direction. Values are ABI tags.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum Direction {
    Up = 1,
    Down = 2,
}

impl Direction {
    #[must_use]
    pub fn from_raw(raw: u32) -> Option<Self> {
        match raw {
            1 => Some(Self::Up),
            2 => Some(Self::Down),
            _ => None,
        }
    }
}

/// A request matched by the local grammar.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Intent {
    /// "show me the search field"
    ShowSearchField,
    /// "focus search"
    FocusSearch,
    /// "scroll up" / "scroll down"
    Scroll(Direction),
    /// "type {literal}": the literal exactly as the user supplied it.
    Type(String),
    /// "click {label}": the label normalized for matching (see [`normalize_label`]).
    Click(String),
    /// "find the settings icon"
    FindSettings,
    /// "find search and type {literal}" or "find search then type {literal}"
    FindSearchAndType(String),
}

/// ABI tags describing what a decision is about.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum IntentKind {
    None = 0,
    ShowSearchField = 1,
    FocusSearch = 2,
    Scroll = 3,
    Type = 4,
    Click = 5,
    FindSettings = 6,
    FindSearchAndType = 7,
    /// Outside the local grammar; eligible only for the opted-in remote path.
    Open = 8,
}

impl Intent {
    #[must_use]
    pub fn kind(&self) -> IntentKind {
        match self {
            Self::ShowSearchField => IntentKind::ShowSearchField,
            Self::FocusSearch => IntentKind::FocusSearch,
            Self::Scroll(_) => IntentKind::Scroll,
            Self::Type(_) => IntentKind::Type,
            Self::Click(_) => IntentKind::Click,
            Self::FindSettings => IntentKind::FindSettings,
            Self::FindSearchAndType(_) => IntentKind::FindSearchAndType,
        }
    }

    /// The literal text the user asked to insert, if any.
    #[must_use]
    pub fn literal(&self) -> Option<&str> {
        match self {
            Self::Type(text) | Self::FindSearchAndType(text) => Some(text),
            _ => None,
        }
    }
}

/// Why a literal payload was rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LiteralError {
    Empty,
    ControlCharacter,
    LineBreak,
    TooLong,
}

/// Why a request did not produce an [`Intent`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ParseError {
    /// Empty or whitespace-only request.
    Empty,
    /// The request exceeds [`MAX_REQUEST_BYTES`].
    TooLong,
    /// A control character or line break outside a literal payload.
    ControlCharacter,
    /// A `type` command with a malformed literal. Ask for clarification.
    Literal(LiteralError),
    /// A `click` command with an empty, overlong or malformed label.
    InvalidLabel,
    /// Not in the local grammar. Only this error may use the remote path.
    Unrecognized,
}

const SEARCH_AND_TYPE: [[&str; 4]; 2] = [
    ["find", "search", "and", "type"],
    ["find", "search", "then", "type"],
];

/// Parses a final request (typed or a final voice transcript).
///
/// # Errors
///
/// The [`ParseError`] that explains why the request is not a local intent;
/// only [`ParseError::Unrecognized`] may take the remote path.
pub fn parse(request: &str) -> Result<Intent, ParseError> {
    if request.len() > MAX_REQUEST_BYTES {
        return Err(ParseError::TooLong);
    }
    if request.trim().is_empty() {
        return Err(ParseError::Empty);
    }
    // Outer line breaks are not stripped: they are rejected like inner ones.
    let text = trim_horizontal(request);
    for words in &SEARCH_AND_TYPE {
        if let Some(payload) = strip_command(text, words)? {
            return validate_literal(payload)
                .map(|literal| Intent::FindSearchAndType(literal.to_owned()))
                .map_err(ParseError::Literal);
        }
    }
    if let Some(payload) = strip_command(text, &["type"])? {
        return validate_literal(payload)
            .map(|literal| Intent::Type(literal.to_owned()))
            .map_err(ParseError::Literal);
    }
    let click = strip_command(text, &["click"]).map_err(|error| match error {
        ParseError::Literal(_) => ParseError::InvalidLabel,
        other => other,
    })?;
    if let Some(payload) = click {
        if payload.chars().any(is_disallowed_in_command) {
            return Err(ParseError::InvalidLabel);
        }
        let label = normalize_label(payload);
        if label.is_empty() || label.len() > MAX_LABEL_BYTES {
            return Err(ParseError::InvalidLabel);
        }
        return Ok(Intent::Click(label));
    }
    if text.chars().any(is_disallowed_in_command) {
        return Err(ParseError::ControlCharacter);
    }
    let words: Vec<String> = text
        .split_whitespace()
        .map(str::to_ascii_lowercase)
        .collect();
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["show", "me", "the", "search", "field"] => Ok(Intent::ShowSearchField),
        ["focus", "search"] => Ok(Intent::FocusSearch),
        ["scroll", "up"] => Ok(Intent::Scroll(Direction::Up)),
        ["scroll", "down"] => Ok(Intent::Scroll(Direction::Down)),
        ["find", "the", "settings", "icon"] => Ok(Intent::FindSettings),
        _ => Err(ParseError::Unrecognized),
    }
}

/// Validates a free-form goal without interpreting it. Returns the text
/// handed to the open path: the request with outer whitespace other than line
/// breaks stripped, otherwise byte for byte.
///
/// The checks are exactly those an unrecognized request passes in [`parse`],
/// so a goal is accepted whenever the same text outside the grammar would be.
/// No command word is matched: `focus search` is as open as any other goal.
///
/// # Errors
///
/// [`ParseError::TooLong`] above [`MAX_REQUEST_BYTES`] (before stripping),
/// [`ParseError::Empty`] when only whitespace remains, and
/// [`ParseError::ControlCharacter`] for a line break (outer ones included),
/// a bidirectional control or another control character other than
/// horizontal whitespace.
pub fn validate_goal(request: &str) -> Result<&str, ParseError> {
    if request.len() > MAX_REQUEST_BYTES {
        return Err(ParseError::TooLong);
    }
    if request.trim().is_empty() {
        return Err(ParseError::Empty);
    }
    let text = trim_horizontal(request);
    if text.chars().any(is_disallowed_in_command) {
        return Err(ParseError::ControlCharacter);
    }
    Ok(text)
}

/// Strips outer whitespace other than line breaks.
#[must_use]
pub fn trim_horizontal(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() && !is_line_break(c))
}

/// The command a request was addressed to, for reporting a parse error:
/// `FindSearchAndType`, `Type` or `Click` when the request starts with that
/// command's words, otherwise `None`.
#[must_use]
pub fn attempted_intent(request: &str) -> IntentKind {
    let text = trim_horizontal(request);
    // A literal error is reported only after every command word matched.
    let starts = |words: &[&str]| {
        matches!(
            strip_command(text, words),
            Ok(Some(_)) | Err(ParseError::Literal(_))
        )
    };
    if SEARCH_AND_TYPE.iter().any(|words| starts(words)) {
        IntentKind::FindSearchAndType
    } else if starts(&["type"]) {
        IntentKind::Type
    } else if starts(&["click"]) {
        IntentKind::Click
    } else {
        IntentKind::None
    }
}

/// Matches `words` (ASCII case-insensitive, separated by whitespace runs) at
/// the start of `text`, which has no outer whitespace. Returns the payload
/// after the delimiter (empty when the request ends after the last word), or
/// `None` when the prefix does not match.
fn strip_command<'a>(text: &'a str, words: &[&str]) -> Result<Option<&'a str>, ParseError> {
    let mut rest = text;
    for (index, word) in words.iter().enumerate() {
        if index > 0 {
            let trimmed = rest.trim_start();
            if trimmed.len() == rest.len() {
                return Ok(None);
            }
            if rest[..rest.len() - trimmed.len()]
                .chars()
                .any(is_disallowed_in_command)
            {
                return Err(ParseError::ControlCharacter);
            }
            rest = trimmed;
        }
        let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
        if !rest[..end].eq_ignore_ascii_case(word) {
            return Ok(None);
        }
        rest = &rest[end..];
    }
    // Either the request ends here or a whitespace delimiter follows.
    let payload = rest.trim_start();
    if rest.len() != payload.len() && rest[..rest.len() - payload.len()].contains(is_line_break) {
        // A line break as the delimiter would make the payload ambiguous.
        return Err(ParseError::Literal(LiteralError::LineBreak));
    }
    Ok(Some(payload))
}

/// Validates a literal payload without modifying it.
///
/// # Errors
///
/// The [`LiteralError`] for an empty, overlong or malformed payload.
pub fn validate_literal(payload: &str) -> Result<&str, LiteralError> {
    if payload.trim().is_empty() {
        return Err(LiteralError::Empty);
    }
    if payload.len() > MAX_LITERAL_BYTES {
        return Err(LiteralError::TooLong);
    }
    if payload.contains(is_line_break) {
        return Err(LiteralError::LineBreak);
    }
    if payload
        .chars()
        .any(|c| c.is_control() || is_bidi_control(c))
    {
        return Err(LiteralError::ControlCharacter);
    }
    Ok(payload)
}

/// Normalizes a label for matching: outer whitespace stripped, inner runs
/// collapsed to one space, Unicode lowercase. Locale independent.
pub fn normalize_label(label: &str) -> String {
    let mut out = String::with_capacity(label.len());
    for word in label.split_whitespace() {
        if !out.is_empty() {
            out.push(' ');
        }
        out.extend(word.chars().flat_map(char::to_lowercase));
    }
    out
}

pub(crate) fn is_line_break(c: char) -> bool {
    matches!(
        c,
        '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}'
    )
}

/// Bidirectional embedding, override and isolate controls can make a preview
/// display differently from the inserted text.
pub(crate) fn is_bidi_control(c: char) -> bool {
    matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
}

/// Command words and labels may be separated by any whitespace except line
/// breaks. Literal payloads are stricter (see [`validate_literal`]).
pub(crate) fn is_disallowed_in_command(c: char) -> bool {
    is_line_break(c) || is_bidi_control(c) || (c.is_control() && !c.is_whitespace())
}

/// Characters never accepted in an approved label or model explanation.
pub(crate) fn is_disallowed_in_text(c: char) -> bool {
    c.is_control() || is_line_break(c) || is_bidi_control(c)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_phrases() {
        assert_eq!(
            parse("  Show  me THE search\tfield "),
            Ok(Intent::ShowSearchField)
        );
        assert_eq!(parse("scroll Down"), Ok(Intent::Scroll(Direction::Down)));
        assert_eq!(parse("scroll"), Err(ParseError::Unrecognized));
        assert_eq!(parse("focus search."), Err(ParseError::Unrecognized));
    }

    #[test]
    fn literal_is_preserved() {
        assert_eq!(
            parse("type  Hello,  World "),
            Ok(Intent::Type("Hello,  World".into()))
        );
        assert_eq!(
            parse("typewriter"),
            Err(ParseError::Unrecognized),
            "command word must be whole"
        );
    }
}

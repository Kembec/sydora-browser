//! Thin wrapper over adblock-rust: compile lists, decide requests, cosmetic
//! selectors, and a hashed compiled-engine cache.

use std::collections::HashSet;
use std::str::FromStr;

use adblock::lists::{FilterParseError, FilterSet, ParseOptions, ParsedLine, parse_filter};
use adblock::request::Request;
use adblock::url_parser;
use serde::{Deserialize, Serialize};

use crate::hex;
use crate::manifest::sha256;
use crate::policy::ProfilePolicy;

/// The adblock-rust version the cache format is tied to. adblock-rust only
/// promises its serialized form as a cache, not across versions.
pub const ADBLOCK_VERSION: &str = "0.13.6";

const CACHE_MAGIC: &[u8; 8] = b"SYDPRV01";

/// Request types, as Chromium's network service reports them
/// (`network::mojom::RequestDestination` mapped by the engine hook).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RequestType {
    Document,
    Subdocument,
    Script,
    Stylesheet,
    Image,
    Font,
    Media,
    Xhr,
    Ping,
    Websocket,
    Other,
}

impl RequestType {
    /// The type string adblock-rust understands.
    pub fn as_adblock(self) -> &'static str {
        match self {
            RequestType::Document => "document",
            RequestType::Subdocument => "sub_frame",
            RequestType::Script => "script",
            RequestType::Stylesheet => "stylesheet",
            RequestType::Image => "image",
            RequestType::Font => "font",
            RequestType::Media => "media",
            RequestType::Xhr => "xmlhttprequest",
            RequestType::Ping => "ping",
            RequestType::Websocket => "websocket",
            RequestType::Other => "other",
        }
    }
}

impl FromStr for RequestType {
    type Err = ();
    fn from_str(s: &str) -> Result<Self, ()> {
        Ok(match s {
            "document" => RequestType::Document,
            "subdocument" | "sub_frame" => RequestType::Subdocument,
            "script" => RequestType::Script,
            "stylesheet" => RequestType::Stylesheet,
            "image" => RequestType::Image,
            "font" => RequestType::Font,
            "media" => RequestType::Media,
            "xhr" | "xmlhttprequest" | "fetch" => RequestType::Xhr,
            "ping" | "beacon" => RequestType::Ping,
            "websocket" => RequestType::Websocket,
            "other" => RequestType::Other,
            _ => return Err(()),
        })
    }
}

/// Why a decision came out the way it did. Shown in the Shield UI.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    /// No rule matched.
    NoMatch,
    /// A blocking rule matched (see `filter`).
    Blocked,
    /// A blocking rule matched, but a list exception (`@@`) overrode it.
    ListException,
    /// The user turned protection off for the page's site.
    SiteException,
    /// A rule matched a request to the page's own site, and the policy
    /// (Balanced) does not block first-party requests.
    FirstPartyAllowed,
    /// The URL could not be parsed; the request is left to the browser.
    InvalidUrl,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Decision {
    pub block: bool,
    /// A list exception (`@@...`) matched.
    pub exception: bool,
    /// Body to serve instead (`$redirect`); only when redirect resources are
    /// registered, which this slice does not do.
    pub redirect: Option<String>,
    /// `$removeparam` result, to use when the request is not blocked.
    pub rewritten_url: Option<String>,
    /// The matching rule's text, when compiled with `keep_rule_text`.
    pub filter: Option<String>,
    pub exception_filter: Option<String>,
    pub third_party: bool,
    pub reason: Reason,
}

impl Decision {
    fn allow(reason: Reason) -> Self {
        Decision {
            block: false,
            exception: false,
            redirect: None,
            rewritten_url: None,
            filter: None,
            exception_filter: None,
            third_party: false,
            reason,
        }
    }
}

/// Cosmetic filtering for one page. Deliberately no script field: scriptlet
/// injection is not done by this crate (see the crate docs).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Cosmetic {
    /// Selectors to hide (`display: none !important`), sorted.
    pub hide_selectors: Vec<String>,
    /// JSON-encoded procedural filters (`:has-text`, `:remove()`...), sorted.
    pub procedural_actions: Vec<String>,
    /// Class/id selectors exempt from generic hiding on this page.
    pub generic_exceptions: HashSet<String>,
    /// `$generichide` matched: don't ask for generic selectors.
    pub generichide: bool,
    /// Procedural `:style()` actions dropped because their CSS could load
    /// or run something (`url(`, `expression(`, escapes...).
    pub rejected_actions: usize,
}

/// `:style()` arguments are CSS declarations a list asks the page to apply.
/// Hiding and restyling is the list's job; fetching URLs (tracking pixels,
/// `javascript:`), old IE `expression()`, escapes that hide those, or
/// anything that could close the declaration block is not. Same spirit as
/// uBlock Origin's `:style()` restrictions.
pub fn safe_style_declarations(arg: &str) -> bool {
    let lower = arg.to_ascii_lowercase();
    const DENY: &[&str] = &[
        "url(",
        "image-set(",
        "image(",
        "expression(",
        "javascript:",
        "@import",
        "\\",
        "/*",
        "{",
        "}",
        "<",
    ];
    !DENY.iter().any(|d| lower.contains(d))
}

fn action_is_safe(action_json: &str) -> bool {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(action_json) else {
        return false;
    };
    match value.get("action") {
        Some(action) if action.get("type").and_then(|t| t.as_str()) == Some("style") => action
            .get("arg")
            .and_then(|a| a.as_str())
            .is_some_and(safe_style_declarations),
        _ => true,
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct CompileOptions {
    /// Keep each rule's text so decisions can name the matching rule (Shield
    /// "reasons"). Costs memory; measured in the benchmark.
    pub keep_rule_text: bool,
}

/// One verified list to compile.
#[derive(Clone, Copy, Debug)]
pub struct ListSource<'a> {
    pub list_id: &'a str,
    pub sequence: u64,
    pub sha256: &'a str,
    pub text: &'a str,
}

/// Which lists (and versions) a compiled engine was built from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompiledFrom {
    pub list_id: String,
    pub sequence: u64,
    pub sha256: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CacheMeta {
    pub adblock_version: String,
    pub keep_rule_text: bool,
    pub lists: Vec<CompiledFrom>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum CacheError {
    BadHeader,
    BadMeta,
    /// SHA-256 of the engine bytes doesn't match: corrupt or tampered.
    HashMismatch,
    /// Built by another adblock-rust version: recompile instead.
    VersionMismatch(String),
    Deserialize(String),
}

/// Counts from a pass over a list's lines with adblock-rust's own parser.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct ListStats {
    pub lines: usize,
    pub network: usize,
    pub cosmetic: usize,
    /// Comments, blank lines, headers, and `$popup` rules (adblock-rust
    /// leaves popups to the browser): ignored, not errors.
    pub ignored: usize,
    /// Lines that look like rules but don't parse (including syntax
    /// adblock-rust refuses, e.g. AdGuard's `#%#` and invalid CSS).
    pub errors: usize,
}

impl ListStats {
    pub fn rules(&self) -> usize {
        self.network + self.cosmetic
    }
}

fn is_popup_rule(line: &str) -> bool {
    line.rsplit_once('$')
        .is_some_and(|(_, options)| options.split(',').any(|o| o == "popup"))
}

pub fn list_stats(text: &str) -> ListStats {
    let mut stats = ListStats::default();
    for line in text.lines() {
        stats.lines += 1;
        match parse_filter(line, false, ParseOptions::default()) {
            Ok(ParsedLine::Network(_)) => stats.network += 1,
            Ok(ParsedLine::Cosmetic(_)) => stats.cosmetic += 1,
            Err(FilterParseError::Empty | FilterParseError::Unsupported) => stats.ignored += 1,
            // `$popup` rules (about 2,800 in EasyList on 2026-12-08) are a
            // feature adblock-rust leaves to the browser, not a malformed line.
            Err(FilterParseError::Network(_)) if is_popup_rule(line) => stats.ignored += 1,
            Err(_) => stats.errors += 1,
        }
    }
    stats
}

pub struct PrivacyEngine {
    inner: adblock::Engine,
    meta: CacheMeta,
}

impl PrivacyEngine {
    /// Compiles lists into an engine. 60-100 ms for EasyList + EasyPrivacy
    /// on an M3 Pro (docs/PRIVACY-ENGINE.md), about 10x a cache load: call
    /// it off the critical path, then swap the result in.
    pub fn compile(lists: &[ListSource<'_>], options: CompileOptions) -> Self {
        let mut set = FilterSet::new(options.keep_rule_text);
        for list in lists {
            // Default ParseOptions: standard syntax, no elevated scriptlet
            // permissions. Lists are untrusted.
            set.add_filter_list(list.text.to_string(), ParseOptions::default());
        }
        PrivacyEngine {
            inner: adblock::Engine::new_with_filter_set(set),
            meta: CacheMeta {
                adblock_version: ADBLOCK_VERSION.to_string(),
                keep_rule_text: options.keep_rule_text,
                lists: lists
                    .iter()
                    .map(|l| CompiledFrom {
                        list_id: l.list_id.to_string(),
                        sequence: l.sequence,
                        sha256: l.sha256.to_string(),
                    })
                    .collect(),
            },
        }
    }

    pub fn meta(&self) -> &CacheMeta {
        &self.meta
    }

    /// Network decision for one request. `source_url` is the top-level
    /// page's URL (the site the user sees).
    pub fn check(
        &self,
        url: &str,
        source_url: &str,
        request_type: RequestType,
        profile: &ProfilePolicy,
    ) -> Decision {
        if !profile.exceptions.is_empty() {
            if let Some(source) = url_parser::parse_url(source_url) {
                if profile.exceptions.covering(source.hostname()).is_some() {
                    return Decision::allow(Reason::SiteException);
                }
            }
        }
        let request = match Request::new(url, source_url, request_type.as_adblock(), "GET") {
            Ok(r) => r,
            Err(_) => return Decision::allow(Reason::InvalidUrl),
        };
        let result = self.inner.check_network_request(&request);
        let third_party = request.is_third_party;
        let matched = result.should_block();
        let exception = result.exception.is_some();

        let reason = if matched {
            if !third_party && !result.important && !profile.policy.block_first_party() {
                Reason::FirstPartyAllowed
            } else {
                Reason::Blocked
            }
        } else if exception {
            Reason::ListException
        } else {
            Reason::NoMatch
        };
        let block = reason == Reason::Blocked;
        let rule_text = |info: &Option<adblock::sourcemap::FilterRuleDebugInfo>| {
            info.as_ref().and_then(|i| i.raw_line.clone())
        };
        Decision {
            block,
            exception,
            redirect: if block { result.redirect } else { None },
            rewritten_url: if block { None } else { result.rewritten_url },
            filter: rule_text(&result.filter),
            exception_filter: rule_text(&result.exception),
            third_party,
            reason,
        }
    }

    /// Hostname-specific cosmetic filtering for a page.
    pub fn cosmetic(&self, page_url: &str, profile: &ProfilePolicy) -> Cosmetic {
        if !profile.policy.cosmetic() {
            return Cosmetic::default();
        }
        if let Some(page) = url_parser::parse_url(page_url) {
            if profile.exceptions.covering(page.hostname()).is_some() {
                return Cosmetic::default();
            }
        }
        let r = self.inner.url_cosmetic_resources(page_url);
        // r.injected_script is intentionally dropped: no resources are
        // registered, so it is always empty here, and this crate never
        // hands script text to the browser.
        let mut hide_selectors: Vec<String> = r.hide_selectors.into_iter().collect();
        hide_selectors.sort();
        let total = r.procedural_actions.len();
        let mut procedural_actions: Vec<String> = r
            .procedural_actions
            .into_iter()
            .filter(|a| action_is_safe(a))
            .collect();
        procedural_actions.sort();
        Cosmetic {
            rejected_actions: total - procedural_actions.len(),
            hide_selectors,
            procedural_actions,
            generic_exceptions: r.exceptions,
            generichide: r.generichide,
        }
    }

    /// Generic selectors for classes and ids seen on a page (called as the
    /// page's DOM grows; skip when `generichide`).
    pub fn generic_selectors(
        &self,
        classes: &[&str],
        ids: &[&str],
        exceptions: &HashSet<String>,
    ) -> Vec<String> {
        self.inner
            .hidden_class_id_selectors(classes.iter(), ids.iter(), exceptions)
    }

    /// The compiled form for the on-disk cache:
    /// `magic | meta length (u32 LE) | meta JSON | SHA-256(engine) | engine`.
    ///
    /// adblock-rust checks its own bytes with SeaHash (not cryptographic)
    /// and, for its own version, skips FlatBuffer verification on load; the
    /// SHA-256 here is checked before adblock-rust ever sees the bytes.
    pub fn to_cache(&self) -> Vec<u8> {
        let engine = self.inner.serialize();
        let meta = serde_json::to_vec(&self.meta).expect("meta serializes");
        let mut out = Vec::with_capacity(8 + 4 + meta.len() + 32 + engine.len());
        out.extend_from_slice(CACHE_MAGIC);
        out.extend_from_slice(&(meta.len() as u32).to_le_bytes());
        out.extend_from_slice(&meta);
        out.extend_from_slice(&sha256(&engine));
        out.extend_from_slice(&engine);
        out
    }

    pub fn from_cache(bytes: &[u8]) -> Result<Self, CacheError> {
        let rest = bytes
            .strip_prefix(CACHE_MAGIC)
            .ok_or(CacheError::BadHeader)?;
        if rest.len() < 4 {
            return Err(CacheError::BadHeader);
        }
        let (len, rest) = rest.split_at(4);
        let meta_len = u32::from_le_bytes(len.try_into().expect("4 bytes")) as usize;
        if rest.len() < meta_len + 32 || meta_len > 1 << 20 {
            return Err(CacheError::BadHeader);
        }
        let (meta, rest) = rest.split_at(meta_len);
        let meta: CacheMeta = serde_json::from_slice(meta).map_err(|_| CacheError::BadMeta)?;
        if meta.adblock_version != ADBLOCK_VERSION {
            return Err(CacheError::VersionMismatch(meta.adblock_version));
        }
        let (digest, engine) = rest.split_at(32);
        if sha256(engine) != digest {
            return Err(CacheError::HashMismatch);
        }
        let mut inner = adblock::Engine::default();
        inner
            .deserialize(engine)
            .map_err(|e| CacheError::Deserialize(format!("{e:?}")))?;
        Ok(PrivacyEngine { inner, meta })
    }
}

/// SHA-256 of list text as lower-case hex (what manifests carry).
pub fn sha256_hex(data: &[u8]) -> String {
    hex::encode(&sha256(data))
}

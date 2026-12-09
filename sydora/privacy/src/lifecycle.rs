//! Filter-list lifecycle: verify, compile, swap, and fall back.
//!
//! Rules:
//! - Nothing is compiled from a list whose envelope signature, manifest,
//!   size and SHA-256 don't all check out.
//! - A manifest older than the last accepted one (lower sequence) is a
//!   rollback and is refused; an expired one is refused (freeze attack) and
//!   an active list past its expiry is reported as stale.
//! - Any failure leaves the last-known-good engine active and is recorded;
//!   [`FilterLifecycle::status`] always says which state is active. The only
//!   way to have no engine is never to have had a verified one, and that is
//!   reported as [`ProtectionState::Unprotected`], never hidden.
//!
//! Compilation runs inside [`FilterLifecycle::apply_update`]. The browser
//! owns the lifecycle on a background sequence and hands
//! [`FilterLifecycle::active`] (an `Arc`) to the request path, so request
//! checks never wait for a compile.

use std::collections::{BTreeMap, HashMap};
use std::fmt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::Arc;

use serde::Serialize;

use crate::engine::{CompileOptions, ListSource, PrivacyEngine, list_stats};
use crate::manifest::{Expiry, ListManifest, TrustedKeys, verify_content, verify_envelope};

/// Bounds on everything an update can make the client hold or do.
#[derive(Clone, Debug)]
pub struct Limits {
    pub max_envelope_bytes: usize,
    pub max_list_bytes: usize,
    pub max_total_bytes: usize,
    /// Longest `expires_at - published_at` accepted.
    pub max_validity_secs: u64,
    pub max_clock_skew_secs: u64,
    /// A list with fewer rules than this is refused as malformed.
    pub min_rules: usize,
    /// Refused when `errors / (rules + errors)` is above this.
    pub max_error_ratio: f64,
}

impl Default for Limits {
    fn default() -> Self {
        Limits {
            max_envelope_bytes: 64 * 1024,
            // EasyList was 2.1 MB and EasyPrivacy 1.5 MB on 2026-12-08.
            max_list_bytes: 16 * 1024 * 1024,
            max_total_bytes: 48 * 1024 * 1024,
            max_validity_secs: 30 * 24 * 3600,
            max_clock_skew_secs: 3600,
            min_rules: 1,
            // EasyList 0.009 %, EasyPrivacy 0.005 % on 2026-12-08 (bench).
            max_error_ratio: 0.05,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LifecycleError {
    BadKey,
    EnvelopeTooLarge(usize),
    MalformedManifest,
    UnknownKey,
    BadSignature,
    UnknownList(String),
    WrongList {
        expected: String,
        got: String,
    },
    ListTooLarge(u64),
    TotalTooLarge(u64),
    BadValidityWindow,
    FromTheFuture,
    Expired {
        list_id: String,
        expired_at: u64,
    },
    Rollback {
        list_id: String,
        accepted: u64,
        offered: u64,
    },
    SizeMismatch {
        declared: u64,
        actual: u64,
    },
    HashMismatch,
    MalformedList(&'static str),
    TooFewRules {
        rules: usize,
    },
    TooManyErrors {
        errors: usize,
        rules: usize,
    },
    CompileFailed,
    /// A stored list no longer matches its accepted manifest.
    ArchiveCorrupt(String),
    Archive(String),
}

impl fmt::Display for LifecycleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for LifecycleError {}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Failure {
    pub list_id: String,
    pub error: LifecycleError,
    pub at: u64,
}

/// What protection is running. Most severe first: the UI shows this.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum ProtectionState {
    /// No verified engine has ever been built. Requests are not filtered;
    /// the UI must say so.
    Unprotected { failure: Option<Failure> },
    /// Active lists are past their manifest's expiry: no fresh signed
    /// update has arrived (offline, or updates withheld). Still filtering.
    Stale { lists: Vec<String> },
    /// The latest update failed; the previous verified engine is active.
    LastKnownGood { failure: Failure },
    /// Every list verified, fresh, and the latest update applied.
    Current,
}

#[derive(Clone, Debug, Serialize)]
pub struct ActiveList {
    pub list_id: String,
    pub sequence: u64,
    pub expires_at: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct Status {
    pub state: ProtectionState,
    pub lists: Vec<ActiveList>,
    pub last_failure: Option<Failure>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdateOutcome {
    Applied {
        list_id: String,
        from: Option<u64>,
        to: u64,
    },
    /// Same sequence and hash as the active one: nothing to do.
    Unchanged,
}

/// A verified list as stored: the signed envelope and the text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoredList {
    pub envelope: Vec<u8>,
    pub content: Vec<u8>,
}

/// Where accepted lists are kept between compiles and launches. Whatever
/// comes back is verified again before use.
pub trait ListArchive {
    fn load(&self, list_id: &str) -> Result<Option<StoredList>, String>;
    fn store(&mut self, list_id: &str, list: &StoredList) -> Result<(), String>;
}

#[derive(Default)]
pub struct MemoryArchive {
    lists: HashMap<String, StoredList>,
}

impl MemoryArchive {
    pub fn new() -> Self {
        Self::default()
    }
    /// For tests: change stored bytes behind the lifecycle's back.
    pub fn tamper(&mut self, list_id: &str, f: impl FnOnce(&mut StoredList)) {
        if let Some(l) = self.lists.get_mut(list_id) {
            f(l);
        }
    }
}

impl ListArchive for MemoryArchive {
    fn load(&self, list_id: &str) -> Result<Option<StoredList>, String> {
        Ok(self.lists.get(list_id).cloned())
    }
    fn store(&mut self, list_id: &str, list: &StoredList) -> Result<(), String> {
        self.lists.insert(list_id.to_string(), list.clone());
        Ok(())
    }
}

/// One folder: `<id>.manifest.json` and `<id>.txt`, written to a temporary
/// name and renamed, so a crash leaves the old or the new file, never half.
pub struct DirArchive {
    dir: PathBuf,
}

impl DirArchive {
    pub fn new(dir: impl Into<PathBuf>) -> std::io::Result<Self> {
        let dir = dir.into();
        std::fs::create_dir_all(&dir)?;
        Ok(DirArchive { dir })
    }

    fn write_atomic(&self, name: &str, bytes: &[u8]) -> std::io::Result<()> {
        let tmp = self.dir.join(format!(".{name}.tmp"));
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(&tmp, self.dir.join(name))
    }
}

impl ListArchive for DirArchive {
    fn load(&self, list_id: &str) -> Result<Option<StoredList>, String> {
        let envelope = self.dir.join(format!("{list_id}.manifest.json"));
        let content = self.dir.join(format!("{list_id}.txt"));
        match (std::fs::read(envelope), std::fs::read(content)) {
            (Ok(envelope), Ok(content)) => Ok(Some(StoredList { envelope, content })),
            (Err(e), _) | (_, Err(e)) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            (Err(e), _) | (_, Err(e)) => Err(e.to_string()),
        }
    }

    fn store(&mut self, list_id: &str, list: &StoredList) -> Result<(), String> {
        // Content first: a manifest never points at a list not yet written.
        self.write_atomic(&format!("{list_id}.txt"), &list.content)
            .and_then(|_| self.write_atomic(&format!("{list_id}.manifest.json"), &list.envelope))
            .map_err(|e| e.to_string())
    }
}

fn valid_list_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

pub struct FilterLifecycle<A: ListArchive> {
    keys: TrustedKeys,
    limits: Limits,
    list_ids: Vec<String>,
    options: CompileOptions,
    archive: A,
    accepted: BTreeMap<String, ListManifest>,
    active: Option<Arc<PrivacyEngine>>,
    last_failure: Option<Failure>,
}

impl<A: ListArchive> FilterLifecycle<A> {
    /// `list_ids` are the slots this lifecycle accepts, in compile order.
    pub fn new(
        keys: TrustedKeys,
        limits: Limits,
        list_ids: &[&str],
        options: CompileOptions,
        archive: A,
    ) -> Result<Self, LifecycleError> {
        if let Some(bad) = list_ids.iter().find(|id| !valid_list_id(id)) {
            return Err(LifecycleError::UnknownList(bad.to_string()));
        }
        Ok(FilterLifecycle {
            keys,
            limits,
            list_ids: list_ids.iter().map(|s| s.to_string()).collect(),
            options,
            archive,
            accepted: BTreeMap::new(),
            active: None,
            last_failure: None,
        })
    }

    pub fn archive(&self) -> &A {
        &self.archive
    }

    pub fn archive_mut(&mut self) -> &mut A {
        &mut self.archive
    }

    /// The engine requests are checked against, if any.
    pub fn active(&self) -> Option<Arc<PrivacyEngine>> {
        self.active.clone()
    }

    /// Startup: re-verifies every stored list (signature, hash, size; expiry
    /// only reported), then loads `compiled_cache` if it was built from
    /// exactly those lists, or compiles them. Lists that fail are recorded
    /// and left out; the others still protect.
    pub fn restore(&mut self, compiled_cache: Option<&[u8]>, now: u64) {
        self.accepted.clear();
        for id in self.list_ids.clone() {
            match self.read_verified(&id, now, Expiry::ReportOnly, None) {
                Ok(Some((manifest, _))) => {
                    self.accepted.insert(id, manifest);
                }
                Ok(None) => {}
                Err(error) => self.record_failure(&id, error, now),
            }
        }
        if self.accepted.is_empty() {
            return;
        }
        if let Some(bytes) = compiled_cache {
            if let Ok(engine) = PrivacyEngine::from_cache(bytes) {
                if engine.meta().keep_rule_text == self.options.keep_rule_text
                    && engine.meta().lists == self.compiled_from(&self.accepted)
                {
                    self.active = Some(Arc::new(engine));
                    return;
                }
            }
        }
        match self.compile(&self.accepted.clone(), None, now) {
            Ok(engine) => self.active = Some(Arc::new(engine)),
            Err(error) => self.record_failure("*", error, now),
        }
    }

    /// Verifies and applies one list update. On any error the active engine
    /// is untouched and the failure is recorded.
    pub fn apply_update(
        &mut self,
        list_id: &str,
        envelope: &[u8],
        content: &[u8],
        now: u64,
    ) -> Result<UpdateOutcome, LifecycleError> {
        let result = self.try_apply(list_id, envelope, content, now);
        match &result {
            Ok(UpdateOutcome::Applied { .. }) => {
                if self
                    .last_failure
                    .as_ref()
                    .is_some_and(|f| f.list_id == list_id || f.list_id == "*")
                {
                    self.last_failure = None;
                }
            }
            Ok(UpdateOutcome::Unchanged) => {}
            Err(error) => self.record_failure(list_id, error.clone(), now),
        }
        result
    }

    fn try_apply(
        &mut self,
        list_id: &str,
        envelope: &[u8],
        content: &[u8],
        now: u64,
    ) -> Result<UpdateOutcome, LifecycleError> {
        if !self.list_ids.iter().any(|id| id == list_id) {
            return Err(LifecycleError::UnknownList(list_id.to_string()));
        }
        let manifest = verify_envelope(
            envelope,
            &self.keys,
            list_id,
            now,
            &self.limits,
            Expiry::Enforce,
        )?;
        let previous = self
            .accepted
            .get(list_id)
            .map(|m| (m.sequence, m.sha256.clone()));
        if let Some((sequence, sha)) = &previous {
            if manifest.sequence == *sequence && manifest.sha256 == *sha {
                return Ok(UpdateOutcome::Unchanged);
            }
            if manifest.sequence <= *sequence {
                return Err(LifecycleError::Rollback {
                    list_id: list_id.to_string(),
                    accepted: *sequence,
                    offered: manifest.sequence,
                });
            }
        }
        let total: u64 = self
            .accepted
            .iter()
            .filter(|(id, _)| id.as_str() != list_id)
            .map(|(_, m)| m.size)
            .sum::<u64>()
            + manifest.size;
        if total > self.limits.max_total_bytes as u64 {
            return Err(LifecycleError::TotalTooLarge(total));
        }
        let text = verify_content(&manifest, content, &self.limits)?;
        self.check_rules(text)?;

        let mut next = self.accepted.clone();
        next.insert(list_id.to_string(), manifest.clone());
        let engine = self.compile(&next, Some((list_id, text)), now)?;

        // Commit: store first, so a crash never leaves an engine built from
        // lists the archive doesn't have.
        self.archive
            .store(
                list_id,
                &StoredList {
                    envelope: envelope.to_vec(),
                    content: content.to_vec(),
                },
            )
            .map_err(LifecycleError::Archive)?;
        self.accepted = next;
        self.active = Some(Arc::new(engine));
        Ok(UpdateOutcome::Applied {
            list_id: list_id.to_string(),
            from: previous.map(|(s, _)| s),
            to: manifest.sequence,
        })
    }

    fn check_rules(&self, text: &str) -> Result<(), LifecycleError> {
        let stats = list_stats(text);
        if stats.rules() < self.limits.min_rules {
            return Err(LifecycleError::TooFewRules {
                rules: stats.rules(),
            });
        }
        let ratio = stats.errors as f64 / (stats.rules() + stats.errors).max(1) as f64;
        if ratio > self.limits.max_error_ratio {
            return Err(LifecycleError::TooManyErrors {
                errors: stats.errors,
                rules: stats.rules(),
            });
        }
        Ok(())
    }

    /// Reads a stored list and verifies it against its own signed manifest
    /// (and, when given, against the manifest accepted for it).
    fn read_verified(
        &self,
        list_id: &str,
        now: u64,
        expiry: Expiry,
        expect: Option<&ListManifest>,
    ) -> Result<Option<(ListManifest, String)>, LifecycleError> {
        let Some(stored) = self
            .archive
            .load(list_id)
            .map_err(LifecycleError::Archive)?
        else {
            return Ok(None);
        };
        let corrupt = || LifecycleError::ArchiveCorrupt(list_id.to_string());
        let manifest = verify_envelope(
            &stored.envelope,
            &self.keys,
            list_id,
            now,
            &self.limits,
            expiry,
        )
        .map_err(|_| corrupt())?;
        if expect.is_some_and(|m| *m != manifest) {
            return Err(corrupt());
        }
        verify_content(&manifest, &stored.content, &self.limits).map_err(|_| corrupt())?;
        let text = String::from_utf8(stored.content).map_err(|_| corrupt())?;
        Ok(Some((manifest, text)))
    }

    /// Compiles `lists` in slot order. `fresh` is the just-verified list
    /// not yet in the archive; every other list is re-read and re-verified.
    fn compile(
        &self,
        lists: &BTreeMap<String, ListManifest>,
        fresh: Option<(&str, &str)>,
        now: u64,
    ) -> Result<PrivacyEngine, LifecycleError> {
        let mut texts: Vec<(String, &ListManifest, String)> = Vec::new();
        for id in &self.list_ids {
            let Some(manifest) = lists.get(id) else {
                continue;
            };
            let text = match fresh {
                Some((fresh_id, text)) if fresh_id == id => text.to_string(),
                _ => {
                    self.read_verified(id, now, Expiry::ReportOnly, Some(manifest))?
                        .ok_or_else(|| LifecycleError::ArchiveCorrupt(id.clone()))?
                        .1
                }
            };
            texts.push((id.clone(), manifest, text));
        }
        let sources: Vec<ListSource<'_>> = texts
            .iter()
            .map(|(id, m, text)| ListSource {
                list_id: id,
                sequence: m.sequence,
                sha256: &m.sha256,
                text,
            })
            .collect();
        let options = self.options;
        // adblock-rust parses untrusted text; a panic in it must cost the
        // update, not the protection already running.
        catch_unwind(AssertUnwindSafe(|| {
            PrivacyEngine::compile(&sources, options)
        }))
        .map_err(|_| LifecycleError::CompileFailed)
    }

    fn compiled_from(
        &self,
        lists: &BTreeMap<String, ListManifest>,
    ) -> Vec<crate::engine::CompiledFrom> {
        self.list_ids
            .iter()
            .filter_map(|id| lists.get(id))
            .map(|m| crate::engine::CompiledFrom {
                list_id: m.list_id.clone(),
                sequence: m.sequence,
                sha256: m.sha256.clone(),
            })
            .collect()
    }

    fn record_failure(&mut self, list_id: &str, error: LifecycleError, now: u64) {
        self.last_failure = Some(Failure {
            list_id: list_id.to_string(),
            error,
            at: now,
        });
    }

    pub fn status(&self, now: u64) -> Status {
        let lists: Vec<ActiveList> = self
            .accepted
            .values()
            .map(|m| ActiveList {
                list_id: m.list_id.clone(),
                sequence: m.sequence,
                expires_at: m.expires_at,
            })
            .collect();
        let stale: Vec<String> = lists
            .iter()
            .filter(|l| now >= l.expires_at)
            .map(|l| l.list_id.clone())
            .collect();
        let state = if self.active.is_none() {
            ProtectionState::Unprotected {
                failure: self.last_failure.clone(),
            }
        } else if !stale.is_empty() {
            ProtectionState::Stale { lists: stale }
        } else if let Some(failure) = &self.last_failure {
            ProtectionState::LastKnownGood {
                failure: failure.clone(),
            }
        } else {
            ProtectionState::Current
        };
        Status {
            state,
            lists,
            last_failure: self.last_failure.clone(),
        }
    }
}

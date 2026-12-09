//! Privacy policies (Balanced / Strict / Custom) and per-profile, per-site
//! exceptions.
//!
//! - **Balanced** (default): EasyList + EasyPrivacy; blocks third-party
//!   matches only. A request to the page's own site (same registrable
//!   domain) is allowed even when a list matches it, which is the
//!   conservative choice that breaks the fewest sites (Brave's "standard"
//!   mode behaves the same way). Cosmetic filtering on.
//! - **Strict**: the Balanced lists plus [`STRICT_EXTRA_LISTS`], and
//!   first-party matches are blocked too. adblock-rust has no built-in
//!   heuristics (e.g. "every third-party script"); it only applies rules, so
//!   Strict is "more rules, applied everywhere", not a classifier.
//! - **Custom**: the user's choice of lists and of the two switches.

use std::collections::BTreeSet;

pub const EASYLIST: &str = "easylist";
pub const EASYPRIVACY: &str = "easyprivacy";
/// Lists used by Balanced, in compile order.
pub const BALANCED_LISTS: &[&str] = &[EASYLIST, EASYPRIVACY];
/// Extra list slots for Strict. The slot exists so the lifecycle can verify
/// and roll it like any other list; which upstream list fills it is a
/// product decision recorded in docs/PRIVACY-ENGINE.md.
pub const STRICT_EXTRA_LISTS: &[&str] = &["sydora-strict"];

/// Upper bound on exceptions per profile, so a script or a sync bug can't
/// grow the set without limit.
pub const MAX_SITE_EXCEPTIONS: usize = 10_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomPolicy {
    pub lists: Vec<String>,
    pub block_first_party: bool,
    pub cosmetic: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub enum Policy {
    #[default]
    Balanced,
    Strict,
    Custom(CustomPolicy),
}

impl Policy {
    pub fn lists(&self) -> Vec<String> {
        match self {
            Policy::Balanced => BALANCED_LISTS.iter().map(|s| s.to_string()).collect(),
            Policy::Strict => BALANCED_LISTS
                .iter()
                .chain(STRICT_EXTRA_LISTS)
                .map(|s| s.to_string())
                .collect(),
            Policy::Custom(c) => c.lists.clone(),
        }
    }

    pub fn block_first_party(&self) -> bool {
        match self {
            Policy::Balanced => false,
            Policy::Strict => true,
            Policy::Custom(c) => c.block_first_party,
        }
    }

    pub fn cosmetic(&self) -> bool {
        match self {
            Policy::Balanced | Policy::Strict => true,
            Policy::Custom(c) => c.cosmetic,
        }
    }

    pub fn name(&self) -> &'static str {
        match self {
            Policy::Balanced => "balanced",
            Policy::Strict => "strict",
            Policy::Custom(_) => "custom",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ExceptionError {
    InvalidHost,
    TooMany,
}

/// Sites where protection is off ("allowlist"). An entry `example.com`
/// covers `example.com` and every subdomain. Matched against the top-level
/// page's host (the source of the request), not the request's host: turning
/// protection off for a site means for everything that site loads.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SiteExceptions {
    hosts: BTreeSet<String>,
}

impl SiteExceptions {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, host: &str) -> Result<(), ExceptionError> {
        let host = normalize_host(host).ok_or(ExceptionError::InvalidHost)?;
        if !self.hosts.contains(&host) && self.hosts.len() >= MAX_SITE_EXCEPTIONS {
            return Err(ExceptionError::TooMany);
        }
        self.hosts.insert(host);
        Ok(())
    }

    pub fn remove(&mut self, host: &str) -> bool {
        normalize_host(host).is_some_and(|h| self.hosts.remove(&h))
    }

    pub fn len(&self) -> usize {
        self.hosts.len()
    }

    pub fn is_empty(&self) -> bool {
        self.hosts.is_empty()
    }

    pub fn iter(&self) -> impl Iterator<Item = &str> {
        self.hosts.iter().map(String::as_str)
    }

    /// The entry covering `host`, if any.
    pub fn covering(&self, host: &str) -> Option<&str> {
        if self.hosts.is_empty() {
            return None;
        }
        let host = host.trim_end_matches('.').to_ascii_lowercase();
        let mut candidate = host.as_str();
        loop {
            if let Some(found) = self.hosts.get(candidate) {
                return Some(found.as_str());
            }
            match candidate.split_once('.') {
                Some((_, rest)) if !rest.is_empty() => candidate = rest,
                _ => return None,
            }
        }
    }
}

fn normalize_host(host: &str) -> Option<String> {
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    let valid = !host.is_empty()
        && host.len() <= 253
        && !host.starts_with('.')
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'.');
    valid.then_some(host)
}

/// Everything a check needs to know about the profile making the request.
#[derive(Clone, Debug, Default)]
pub struct ProfilePolicy {
    pub profile_id: String,
    pub policy: Policy,
    pub exceptions: SiteExceptions,
}

impl ProfilePolicy {
    pub fn new(profile_id: &str, policy: Policy) -> Self {
        Self {
            profile_id: profile_id.to_string(),
            policy,
            exceptions: SiteExceptions::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presets() {
        assert_eq!(Policy::Balanced.lists(), vec!["easylist", "easyprivacy"]);
        assert!(!Policy::Balanced.block_first_party());
        assert!(Policy::Strict.lists().len() > Policy::Balanced.lists().len());
        assert!(Policy::Strict.block_first_party());
        let custom = Policy::Custom(CustomPolicy {
            lists: vec!["easyprivacy".into()],
            block_first_party: true,
            cosmetic: false,
        });
        assert_eq!(custom.lists(), vec!["easyprivacy"]);
        assert!(!custom.cosmetic());
    }

    #[test]
    fn exceptions_cover_subdomains_only_downwards() {
        let mut ex = SiteExceptions::new();
        ex.add("Example.com.").unwrap();
        assert_eq!(ex.covering("example.com"), Some("example.com"));
        assert_eq!(ex.covering("www.EXAMPLE.com"), Some("example.com"));
        assert_eq!(ex.covering("notexample.com"), None);
        assert_eq!(ex.covering("com"), None);
        assert!(ex.remove("example.com"));
        assert_eq!(ex.covering("www.example.com"), None);
    }

    #[test]
    fn exceptions_reject_garbage_and_are_bounded() {
        let mut ex = SiteExceptions::new();
        assert_eq!(ex.add(""), Err(ExceptionError::InvalidHost));
        assert_eq!(ex.add("a/b"), Err(ExceptionError::InvalidHost));
        assert_eq!(ex.add("evil.com:443"), Err(ExceptionError::InvalidHost));
        for i in 0..MAX_SITE_EXCEPTIONS {
            ex.add(&format!("s{i}.example")).unwrap();
        }
        assert_eq!(ex.add("one-more.example"), Err(ExceptionError::TooMany));
        // Re-adding an existing entry is fine at the limit.
        ex.add("s0.example").unwrap();
    }
}

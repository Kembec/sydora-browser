//! Counters behind the "Sydora Shield" UI: what was blocked, per tab, per
//! site and per profile, and why. Local only, in memory, bounded; never
//! sent anywhere. Per-site counts are browsing history in disguise: they are
//! cleared with history (`clear_profile`) and never persisted by this crate.

use std::collections::{BTreeMap, HashMap};

use serde::Serialize;

use crate::engine::{Decision, Reason};

/// Distinct sites kept per profile; beyond it, counts go to `other_sites`.
pub const MAX_SITES_PER_PROFILE: usize = 2_000;
/// Distinct blocked hosts (and rules) kept per tab, for the panel's list.
pub const MAX_ENTRIES_PER_TAB: usize = 64;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Counts {
    pub checked: u64,
    pub blocked: u64,
    /// A list `@@` exception un-blocked it.
    pub list_exceptions: u64,
    /// The user's site exception let it through.
    pub site_exceptions: u64,
    /// Matched, but first-party under Balanced.
    pub first_party_allowed: u64,
}

impl Counts {
    fn add(&mut self, reason: Reason) {
        self.checked += 1;
        match reason {
            Reason::Blocked => self.blocked += 1,
            Reason::ListException => self.list_exceptions += 1,
            Reason::SiteException => self.site_exceptions += 1,
            Reason::FirstPartyAllowed => self.first_party_allowed += 1,
            Reason::NoMatch | Reason::InvalidUrl => {}
        }
    }
}

/// What the Shield panel shows for the current tab.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct TabSnapshot {
    pub site: String,
    pub counts: Counts,
    /// Blocked request hosts and how many each, most first.
    pub blocked_hosts: Vec<(String, u64)>,
    /// Rules that blocked (when rule text is kept), most first.
    pub reasons: Vec<(String, u64)>,
    /// Hosts/rules beyond the per-tab bound were counted but not listed.
    pub truncated: bool,
}

#[derive(Default)]
struct TabState {
    profile_id: String,
    site: String,
    counts: Counts,
    hosts: HashMap<String, u64>,
    rules: HashMap<String, u64>,
    truncated: bool,
}

#[derive(Default)]
struct ProfileState {
    totals: Counts,
    sites: BTreeMap<String, Counts>,
    other_sites: Counts,
}

#[derive(Default)]
pub struct ShieldCounters {
    tabs: HashMap<u64, TabState>,
    profiles: HashMap<String, ProfileState>,
}

fn bump(map: &mut HashMap<String, u64>, key: &str, truncated: &mut bool) {
    if let Some(n) = map.get_mut(key) {
        *n += 1;
    } else if map.len() < MAX_ENTRIES_PER_TAB {
        map.insert(key.to_string(), 1);
    } else {
        *truncated = true;
    }
}

fn sorted(map: &HashMap<String, u64>) -> Vec<(String, u64)> {
    let mut v: Vec<(String, u64)> = map.iter().map(|(k, n)| (k.clone(), *n)).collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v
}

impl ShieldCounters {
    pub fn new() -> Self {
        Self::default()
    }

    /// A top-level navigation: the tab's counts start over for `site`.
    pub fn navigated(&mut self, profile_id: &str, tab_id: u64, site: &str) {
        self.tabs.insert(
            tab_id,
            TabState {
                profile_id: profile_id.to_string(),
                site: site.to_string(),
                ..TabState::default()
            },
        );
    }

    pub fn tab_closed(&mut self, tab_id: u64) {
        self.tabs.remove(&tab_id);
    }

    /// Records one decision for a request made by `tab_id`.
    pub fn record(&mut self, tab_id: u64, request_host: &str, decision: &Decision) {
        let Some(tab) = self.tabs.get_mut(&tab_id) else {
            return;
        };
        tab.counts.add(decision.reason);
        if decision.reason == Reason::Blocked {
            bump(&mut tab.hosts, request_host, &mut tab.truncated);
            if let Some(rule) = &decision.filter {
                bump(&mut tab.rules, rule, &mut tab.truncated);
            }
        }
        let profile = self.profiles.entry(tab.profile_id.clone()).or_default();
        profile.totals.add(decision.reason);
        if let Some(site) = profile.sites.get_mut(&tab.site) {
            site.add(decision.reason);
        } else if profile.sites.len() < MAX_SITES_PER_PROFILE {
            profile
                .sites
                .entry(tab.site.clone())
                .or_default()
                .add(decision.reason);
        } else {
            profile.other_sites.add(decision.reason);
        }
    }

    pub fn tab(&self, tab_id: u64) -> Option<TabSnapshot> {
        self.tabs.get(&tab_id).map(|t| TabSnapshot {
            site: t.site.clone(),
            counts: t.counts,
            blocked_hosts: sorted(&t.hosts),
            reasons: sorted(&t.rules),
            truncated: t.truncated,
        })
    }

    pub fn site(&self, profile_id: &str, site: &str) -> Counts {
        self.profiles
            .get(profile_id)
            .and_then(|p| p.sites.get(site))
            .copied()
            .unwrap_or_default()
    }

    pub fn profile(&self, profile_id: &str) -> Counts {
        self.profiles
            .get(profile_id)
            .map(|p| p.totals)
            .unwrap_or_default()
    }

    /// With "clear history": per-site counts go; profile totals stay.
    pub fn clear_profile_sites(&mut self, profile_id: &str) {
        if let Some(p) = self.profiles.get_mut(profile_id) {
            p.sites.clear();
            p.other_sites = Counts::default();
        }
    }
}

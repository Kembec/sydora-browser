mod common;

use common::test_list;
use sydora_privacy::engine::{
    CompileOptions, ListSource, PrivacyEngine, Reason, RequestType, list_stats, sha256_hex,
};
use sydora_privacy::policy::{CustomPolicy, Policy, ProfilePolicy};
use sydora_privacy::shield::ShieldCounters;

fn engine(keep_rule_text: bool) -> PrivacyEngine {
    let text = test_list();
    let sha = sha256_hex(text.as_bytes());
    PrivacyEngine::compile(
        &[ListSource {
            list_id: "test",
            sequence: 1,
            sha256: &sha,
            text: &text,
        }],
        CompileOptions { keep_rule_text },
    )
}

fn balanced() -> ProfilePolicy {
    ProfilePolicy::new("default", Policy::Balanced)
}

const PAGE: &str = "https://site.example/article";

#[test]
fn blocks_third_party_ads_and_trackers() {
    let e = engine(true);
    let d = e.check(
        "https://ads.example/tag.js",
        PAGE,
        RequestType::Script,
        &balanced(),
    );
    assert!(d.block);
    assert_eq!(d.reason, Reason::Blocked);
    assert!(d.third_party);
    assert_eq!(d.filter.as_deref(), Some("||ads.example^"));

    let d = e.check(
        "https://metrics.example/collect?x=1",
        PAGE,
        RequestType::Ping,
        &balanced(),
    );
    assert!(d.block);
    // Same rule, wrong type: not blocked.
    let d = e.check(
        "https://metrics.example/collect?x=1",
        PAGE,
        RequestType::Image,
        &balanced(),
    );
    assert_eq!(d.reason, Reason::NoMatch);

    let d = e.check(
        "https://img.cdn-x.example/banner-ad-300.png",
        PAGE,
        RequestType::Image,
        &balanced(),
    );
    assert!(d.block);
}

#[test]
fn leaves_ordinary_requests_alone() {
    let e = engine(false);
    for (url, ty) in [
        ("https://site.example/app.js", RequestType::Script),
        ("https://cdn.example/lib.js", RequestType::Script),
        ("https://api.example/v1/items", RequestType::Xhr),
        ("https://fonts.example/inter.woff2", RequestType::Font),
    ] {
        let d = e.check(url, PAGE, ty, &balanced());
        assert!(!d.block, "{url}");
        assert_eq!(d.reason, Reason::NoMatch, "{url}");
    }
}

#[test]
fn list_exception_overrides_block_but_not_important() {
    let e = engine(true);
    let d = e.check(
        "https://ads.example/allowed/lib.js",
        PAGE,
        RequestType::Script,
        &balanced(),
    );
    assert!(!d.block);
    assert!(d.exception);
    assert_eq!(d.reason, Reason::ListException);
    assert_eq!(
        d.exception_filter.as_deref(),
        Some("@@||ads.example/allowed/$script")
    );

    // `domain=~` exception inside the rule.
    let d = e.check(
        "https://cdn.example/beacon.js",
        "https://cdn-owner.example/",
        RequestType::Script,
        &balanced(),
    );
    assert!(!d.block);
    let d = e.check(
        "https://cdn.example/beacon.js",
        PAGE,
        RequestType::Script,
        &balanced(),
    );
    assert!(d.block);
}

#[test]
fn site_exception_overrides_everything_for_that_site_only() {
    let e = engine(false);
    let mut p = balanced();
    p.exceptions.add("site.example").unwrap();
    let d = e.check(
        "https://ads.example/tag.js",
        "https://www.site.example/x",
        RequestType::Script,
        &p,
    );
    assert!(!d.block);
    assert_eq!(d.reason, Reason::SiteException);
    // Other sites in the same profile are still protected.
    let d = e.check(
        "https://ads.example/tag.js",
        "https://other.example/",
        RequestType::Script,
        &p,
    );
    assert!(d.block);
    // Other profiles are unaffected by this profile's exceptions.
    let d = e.check(
        "https://ads.example/tag.js",
        "https://www.site.example/x",
        RequestType::Script,
        &balanced(),
    );
    assert!(d.block);
    // And cosmetic filtering is off there too.
    p.exceptions.add("news.example").unwrap();
    assert!(
        e.cosmetic("https://news.example/a", &p)
            .hide_selectors
            .is_empty()
    );
}

#[test]
fn balanced_allows_first_party_strict_blocks_it() {
    let e = engine(false);
    let first_party = ("https://ads.example/self.js", "https://ads.example/home");
    let d = e.check(
        first_party.0,
        first_party.1,
        RequestType::Script,
        &balanced(),
    );
    assert!(!d.block);
    assert_eq!(d.reason, Reason::FirstPartyAllowed);
    let strict = ProfilePolicy::new("work", Policy::Strict);
    let d = e.check(first_party.0, first_party.1, RequestType::Script, &strict);
    assert!(d.block);
    // `$important` blocks first-party even under Balanced.
    let d = e.check(
        "https://news.example/promo/x.js",
        "https://news.example/",
        RequestType::Script,
        &balanced(),
    );
    assert!(d.block);
    // Custom follows its switch.
    let custom = ProfilePolicy::new(
        "c",
        Policy::Custom(CustomPolicy {
            lists: vec!["test".into()],
            block_first_party: true,
            cosmetic: false,
        }),
    );
    assert!(
        e.check(first_party.0, first_party.1, RequestType::Script, &custom)
            .block
    );
    assert!(
        e.cosmetic("https://news.example/", &custom)
            .hide_selectors
            .is_empty()
    );
}

#[test]
fn cosmetic_selectors_for_a_host() {
    let e = engine(false);
    let c = e.cosmetic("https://news.example/story", &balanced());
    assert!(c.hide_selectors.contains(&".ad-slot".to_string()));
    assert!(c.hide_selectors.contains(&".sponsored-box".to_string()));
    assert!(!c.generichide);
    let generic = e.generic_selectors(
        &["generic-ad-banner", "content"],
        &[],
        &c.generic_exceptions,
    );
    assert_eq!(generic, vec![".generic-ad-banner".to_string()]);
    // $generichide exception.
    assert!(e.cosmetic("https://docs.example/", &balanced()).generichide);
    // Unrelated host: no host-specific selectors.
    assert!(
        e.cosmetic("https://site.example/", &balanced())
            .hide_selectors
            .is_empty()
    );
}

/// Hostile-looking lines are data. The scriptlet line parses as a cosmetic
/// rule, but with no scriptlet resources registered adblock-rust produces
/// no script, and this crate's API has no field to carry one. AdGuard's
/// `#%#` raw-JS syntax is refused by the parser.
#[test]
fn hostile_filter_lines_are_inert() {
    let text = test_list();
    let stats = list_stats(&text);
    assert!(stats.errors >= 1, "#%# line refused: {stats:?}");

    let raw = adblock::Engine::new_with_list_text(text.clone());
    let r = raw.url_cosmetic_resources("https://news.example/");
    assert_eq!(
        r.injected_script, "",
        "no script text without registered resources"
    );

    let e = engine(true);
    let c = e.cosmetic("https://news.example/", &balanced());
    let json = serde_json::to_string(&c).unwrap();
    assert!(!json.contains("alert"), "{json}");
    assert!(!json.contains("injected"), "{json}");
    // `:style()` comes back as data for the engine side to apply as CSS.
    // The one that would load a `javascript:` URL never gets that far:
    // adblock-rust's css-validation refuses `url(` at parse time, and this
    // crate's own check (below) would drop it otherwise. A harmless one is kept.
    assert_eq!(c.rejected_actions, 0);
    assert!(!sydora_privacy::engine::safe_style_declarations(
        "background:url(javascript:alert(1))"
    ));
    assert!(!sydora_privacy::engine::safe_style_declarations(
        "width:expression(alert(1))"
    ));
    assert!(!sydora_privacy::engine::safe_style_declarations(
        "color:red} body{x:y"
    ));
    assert!(!sydora_privacy::engine::safe_style_declarations(
        "background:\\75rl(x)"
    ));
    assert!(sydora_privacy::engine::safe_style_declarations(
        "opacity: 0.5; margin: 0"
    ));
    assert!(
        c.procedural_actions
            .iter()
            .any(|a| a.contains("opacity: 0.5"))
    );
    // A selector that tries to close the rule block and add its own CSS is
    // refused by adblock-rust's CSS validation (css-validation feature).
    assert!(!json.contains("background:red"), "{json}");
    // $redirect to a path: with no resources there is no body to serve.
    let d = e.check(
        "https://payload.example/x.js",
        PAGE,
        RequestType::Script,
        &balanced(),
    );
    assert!(d.block);
    assert_eq!(d.redirect, None);
}

#[test]
fn invalid_urls_are_left_to_the_browser() {
    let e = engine(false);
    let d = e.check("not a url", PAGE, RequestType::Script, &balanced());
    assert_eq!(d.reason, Reason::InvalidUrl);
    assert!(!d.block);
}

#[test]
fn shield_counters_per_tab_site_profile() {
    let e = engine(true);
    let p = balanced();
    let mut shield = ShieldCounters::new();
    shield.navigated("default", 1, "site.example");
    for (url, ty) in [
        ("https://ads.example/a.js", RequestType::Script),
        ("https://ads.example/b.js", RequestType::Script),
        ("https://ads.example/allowed/c.js", RequestType::Script),
        ("https://site.example/app.js", RequestType::Script),
    ] {
        let d = e.check(url, PAGE, ty, &p);
        let host = url.split('/').nth(2).unwrap();
        shield.record(1, host, &d);
    }
    let tab = shield.tab(1).unwrap();
    assert_eq!(tab.counts.checked, 4);
    assert_eq!(tab.counts.blocked, 2);
    assert_eq!(tab.counts.list_exceptions, 1);
    assert_eq!(tab.blocked_hosts, vec![("ads.example".to_string(), 2)]);
    assert_eq!(tab.reasons, vec![("||ads.example^".to_string(), 2)]);
    assert_eq!(shield.site("default", "site.example").blocked, 2);
    assert_eq!(shield.profile("default").blocked, 2);
    assert_eq!(shield.profile("other").blocked, 0);

    // New page in the tab: tab counts restart, profile totals stay.
    shield.navigated("default", 1, "news.example");
    assert_eq!(shield.tab(1).unwrap().counts.checked, 0);
    assert_eq!(shield.profile("default").checked, 4);
    shield.clear_profile_sites("default");
    assert_eq!(shield.site("default", "site.example").checked, 0);
    shield.tab_closed(1);
    assert!(shield.tab(1).is_none());
}

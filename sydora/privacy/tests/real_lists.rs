//! Checks against the real EasyList and EasyPrivacy, which are not committed.
//! Set `SYDORA_PRIVACY_LISTS` to a folder holding `easylist.txt` and
//! `easyprivacy.txt`; without it these tests print a note and pass.
//!
//! Expectations follow rules present in the lists fetched on 2026-12-08
//! (quoted next to each case). Lists change: if one of these fails after a
//! list update, check the list before the engine.

use std::path::PathBuf;

use sydora_privacy::engine::{
    CompileOptions, ListSource, PrivacyEngine, Reason, RequestType, sha256_hex,
};
use sydora_privacy::policy::{Policy, ProfilePolicy};

fn load() -> Option<PrivacyEngine> {
    let dir = PathBuf::from(std::env::var_os("SYDORA_PRIVACY_LISTS")?);
    let el = std::fs::read_to_string(dir.join("easylist.txt")).ok()?;
    let ep = std::fs::read_to_string(dir.join("easyprivacy.txt")).ok()?;
    let (s1, s2) = (sha256_hex(el.as_bytes()), sha256_hex(ep.as_bytes()));
    Some(PrivacyEngine::compile(
        &[
            ListSource {
                list_id: "easylist",
                sequence: 1,
                sha256: &s1,
                text: &el,
            },
            ListSource {
                list_id: "easyprivacy",
                sequence: 1,
                sha256: &s2,
                text: &ep,
            },
        ],
        CompileOptions {
            keep_rule_text: true,
        },
    ))
}

macro_rules! engine_or_skip {
    () => {
        match load() {
            Some(e) => e,
            None => {
                eprintln!("SYDORA_PRIVACY_LISTS not set: real-list test skipped");
                return;
            }
        }
    };
}

const NEWS: &str = "https://news.example-daily.com/post/1";

#[test]
fn real_lists_block_known_ads_and_trackers() {
    let e = engine_or_skip!();
    let p = ProfilePolicy::new("p", Policy::Balanced);
    for (url, ty) in [
        // EasyPrivacy: googletagmanager.com / google-analytics.com rules
        (
            "https://www.googletagmanager.com/gtag/js?id=G-ABC123",
            RequestType::Script,
        ),
        (
            "https://www.google-analytics.com/analytics.js",
            RequestType::Script,
        ),
        (
            "https://connect.facebook.net/en_US/fbevents.js",
            RequestType::Script,
        ),
        (
            "https://static.hotjar.com/c/hotjar-123.js?sv=6",
            RequestType::Script,
        ),
        // EasyPrivacy: ||unpkg.com/web-vitals
        (
            "https://unpkg.com/web-vitals@4.2.4/dist/web-vitals.iife.js",
            RequestType::Script,
        ),
        // EasyPrivacy: ||sentry-cdn.com^$third-party,domain=~sentry.dev|~sentry.io
        (
            "https://browser.sentry-cdn.com/8.40.0/bundle.min.js",
            RequestType::Script,
        ),
        // EasyList: doubleclick.net / googlesyndication.com / ||adnxs.com^
        (
            "https://securepubads.g.doubleclick.net/tag/js/gpt.js",
            RequestType::Script,
        ),
        (
            "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js?client=ca-pub-1",
            RequestType::Script,
        ),
        ("https://ib.adnxs.com/ut/v3/prebid", RequestType::Xhr),
        (
            "https://c.amazon-adsystem.com/aax2/apstag.js",
            RequestType::Script,
        ),
    ] {
        let d = e.check(url, NEWS, ty, &p);
        assert!(d.block, "{url}: {d:?}");
        assert!(d.filter.is_some(), "{url}: reason rule kept");
    }
}

#[test]
fn real_lists_leave_developer_requests_alone() {
    let e = engine_or_skip!();
    let p = ProfilePolicy::new("p", Policy::Balanced);
    for (url, src, ty) in [
        (
            "https://github.githubassets.com/assets/vendors-abc.js",
            "https://github.com/x/y",
            RequestType::Script,
        ),
        (
            "https://avatars.githubusercontent.com/u/1?s=64&v=4",
            "https://github.com/x/y",
            RequestType::Image,
        ),
        (
            "https://api.github.com/repos/x/y/commits",
            "https://github.com/x/y",
            RequestType::Xhr,
        ),
        (
            "https://docs.rs/static/rustdoc.css",
            "https://docs.rs/serde",
            RequestType::Stylesheet,
        ),
        // fonts.googleapis.com appears only inside a $csp rule for another site.
        (
            "https://fonts.googleapis.com/css2?family=Inter",
            "https://docs.rs/serde",
            RequestType::Stylesheet,
        ),
        (
            "https://fonts.gstatic.com/s/inter/v13/x.woff2",
            "https://docs.rs/serde",
            RequestType::Font,
        ),
        (
            "https://cdn.jsdelivr.net/npm/lodash@4.17.21/lodash.min.js",
            "https://developer.mozilla.org/en-US/",
            RequestType::Script,
        ),
        (
            "https://unpkg.com/react@18.3.1/umd/react.production.min.js",
            "https://developer.mozilla.org/en-US/",
            RequestType::Script,
        ),
        (
            "https://cdnjs.cloudflare.com/ajax/libs/highlight.js/11.9.0/highlight.min.js",
            "https://stackoverflow.com/q/1",
            RequestType::Script,
        ),
    ] {
        let d = e.check(url, src, ty, &p);
        assert!(!d.block, "{url}: {d:?}");
    }
}

#[test]
fn real_lists_exceptions_and_first_party() {
    let e = engine_or_skip!();
    let balanced = ProfilePolicy::new("p", Policy::Balanced);
    // EasyList: @@||amazon-adsystem.com/aax2/apstag.js$domain=...|time.com|...
    let d = e.check(
        "https://c.amazon-adsystem.com/aax2/apstag.js",
        "https://www.time.com/x",
        RequestType::Script,
        &balanced,
    );
    assert_eq!(d.reason, Reason::ListException, "{d:?}");
    // EasyPrivacy: @@||browser.sentry-cdn.com^$domain=...|menshealth.com|...
    let d = e.check(
        "https://browser.sentry-cdn.com/8.40.0/bundle.min.js",
        "https://www.menshealth.com/",
        RequestType::Script,
        &balanced,
    );
    assert!(!d.block, "{d:?}");
    // EasyPrivacy: ||github.com/_private/browser/stats (first-party on github.com)
    let d = e.check(
        "https://github.com/_private/browser/stats",
        "https://github.com/x/y",
        RequestType::Xhr,
        &balanced,
    );
    assert_eq!(d.reason, Reason::FirstPartyAllowed, "{d:?}");
    let strict = ProfilePolicy::new("p", Policy::Strict);
    let d = e.check(
        "https://github.com/_private/browser/stats",
        "https://github.com/x/y",
        RequestType::Xhr,
        &strict,
    );
    assert!(d.block, "{d:?}");
    // EasyList: @@||github.com^$generichide
    assert!(e.cosmetic("https://github.com/x/y", &balanced).generichide);
}

use sydora_core::index::{display, Entry, Index, Scope};

const DAY: f64 = 86_400.0;
const NOW: f64 = 1_800_000_000.0;

fn entry(profile: &str, url: &str, title: &str, visits: i64, days_ago: f64) -> Entry {
    Entry {
        profile: profile.into(),
        url: url.into(),
        title: title.into(),
        visits,
        last_visit: NOW - days_ago * DAY,
    }
}

fn urls(entries: &[Entry]) -> Vec<&str> {
    entries.iter().map(|entry| entry.url.as_str()).collect()
}

/// What the SQL before this index answered, written plainly.
fn by_hand<'a>(entries: &'a [Entry], query: &str, profile: &str, limit: usize) -> Vec<&'a str> {
    let words: Vec<String> = query.to_lowercase().split_whitespace().map(str::to_owned).collect();
    let mut found: Vec<&Entry> = entries
        .iter()
        .filter(|entry| entry.profile == profile)
        .filter(|entry| {
            words.iter().all(|word| {
                entry.url.to_lowercase().contains(word) || entry.title.to_lowercase().contains(word)
            })
        })
        .collect();
    let rank = |entry: &Entry| entry.visits as f64 * 2.0 + entry.last_visit / DAY;
    found.sort_by(|a, b| rank(b).total_cmp(&rank(a)).then_with(|| a.url.cmp(&b.url)));
    found.into_iter().take(limit).map(|entry| entry.url.as_str()).collect()
}

/// The same numbers every run (a small LCG).
struct Dice(u64);
impl Dice {
    fn roll(&mut self, sides: u64) -> u64 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        (self.0 >> 33) % sides
    }
}

fn random_entries(dice: &mut Dice, count: usize) -> Vec<Entry> {
    let words = ["issue", "Pull", "café", "ÑANDÚ", "a", "docs", "100%", "x_y", "日本語", "build"];
    (0..count)
        .map(|number| {
            let word = |dice: &mut Dice| words[dice.roll(words.len() as u64) as usize];
            let url = format!("https://site{}.example/{}/{number}", dice.roll(30), word(dice));
            let title = format!("{} {} {}", word(dice), word(dice), number % 13);
            let profile = if dice.roll(3) == 0 { "Profile 2" } else { "Default" };
            entry(profile, &url, &title, dice.roll(9) as i64 + 1, dice.roll(400) as f64)
        })
        .collect()
}

#[test]
fn a_search_gives_what_reading_every_page_gives() {
    let mut dice = Dice(7);
    let mut entries = random_entries(&mut dice, 3_000);
    let mut index = Index::build(entries.clone());
    let queries = [
        "a",
        "is",
        "issue",
        "pull docs",
        "CAFÉ",
        "ñandú 1",
        "100%",
        "x_y",
        "日本",
        "site1",
        "e/docs/1",
        "nothing-here",
        "  build  ",
    ];
    for round in 0..4 {
        for query in queries {
            for profile in ["Default", "Profile 2", "Profile 9"] {
                assert_eq!(
                    urls(&index.search(query, Scope::Profile(profile), 8)),
                    by_hand(&entries, query, profile, 8),
                    "{query:?} in {profile}, round {round}"
                );
            }
        }
        // Visits and titles keep the order and the signatures right.
        for step in 0..500 {
            let at = dice.roll(entries.len() as u64) as usize;
            let now = NOW + f64::from(round * 1_000 + step);
            let entry = &mut entries[at];
            if step % 2 == 0 {
                index.record(&entry.profile, &entry.url, "", now);
                entry.visits += 1;
                entry.last_visit = now;
            } else {
                entry.title = format!("Retitled café {step}");
                index.set_title(&entry.profile, &entry.url, &entry.title);
            }
        }
    }
}

#[test]
fn a_wildcard_is_a_plain_character() {
    let index = Index::build(vec![entry("Default", "https://a.example/", "100 percent", 1, 0.0)]);
    assert!(index.search("100%", Scope::Profile("Default"), 8).is_empty());
    assert!(index.search("1_0", Scope::Profile("Default"), 8).is_empty());
}

#[test]
fn a_profile_never_sees_another_ones_pages() {
    let mut index = Index::default();
    index.record("Default", "https://work.example/", "Work", NOW);
    index.record("Profile 2", "https://home.example/", "Home", NOW);
    assert_eq!(urls(&index.search("example", Scope::Profile("Default"), 8)), ["https://work.example/"]);
    assert_eq!(urls(&index.recent(Scope::Profile("Profile 2"), 8)), ["https://home.example/"]);
    assert_eq!(index.complete("ho", "Default"), None);
    assert!(index.search("example", Scope::Profile(""), 8).is_empty());
    assert!(index.recent(Scope::Profile(""), 8).is_empty());
    assert_eq!(index.entry("https://home.example/", "Default"), None);
}

#[test]
fn across_profiles_a_page_comes_once_from_the_one_that_uses_it_most() {
    let index = Index::build(vec![
        entry("Default", "https://both.example/", "Both", 2, 0.0),
        entry("Profile 2", "https://both.example/", "Both", 9, 0.0),
        entry("Default", "https://both.example/other", "Both", 1, 0.0),
    ]);
    let found = index.search("both", Scope::All, 8);
    assert_eq!(urls(&found), ["https://both.example/", "https://both.example/other"]);
    assert_eq!(found[0].profile, "Profile 2");
}

#[test]
fn completion_fills_in_the_most_visited_site_then_page() {
    let index = Index::build(vec![
        entry("Default", "https://www.github.example/a", "", 3, 1.0),
        entry("Default", "https://www.github.example/a/b", "", 4, 1.0),
        entry("Default", "http://gitlab.example:8080/", "", 5, 0.0),
        entry("Default", "https://www.github.example/a/bc?Q=1", "", 1, 0.0),
    ]);
    let complete = |typed: &str| index.complete(typed, "Default").map(|found| (found.text, found.url));
    let some = |text: &str, url: &str| Some((text.to_owned(), url.to_owned()));
    // 8 visits of one site beat 5 of the other.
    assert_eq!(complete("git"), some("github.example", "https://www.github.example/"));
    assert_eq!(complete("GitL"), some("gitlab.example:8080", "http://gitlab.example:8080/"));
    assert_eq!(complete("github.example/a"), some("github.example/a/b", "https://www.github.example/a/b"));
    assert_eq!(
        complete("github.example/a/b"),
        some("github.example/a/bc?Q=1", "https://www.github.example/a/bc?Q=1")
    );
    for none in ["", "github.example", "hub", "git hub", "https://git", "other.example/"] {
        assert_eq!(complete(none), None, "{none:?}");
    }
}

#[test]
fn recent_is_newest_first() {
    let mut dice = Dice(3);
    let mut entries = random_entries(&mut dice, 500);
    let index = Index::build(entries.clone());
    entries.sort_by(|a, b| b.last_visit.total_cmp(&a.last_visit).then_with(|| a.url.cmp(&b.url)));
    assert_eq!(urls(&index.recent(Scope::All, 20)), urls(&entries[..20]));
    assert!(index.recent(Scope::All, 0).is_empty());
}

#[test]
fn an_address_shows_without_scheme_and_www() {
    assert_eq!(display("https://www.site.example/"), "site.example");
    assert_eq!(display("http://site.example/a/"), "site.example/a/");
    assert_eq!(display("https://WWW.site.example"), "site.example");
    assert_eq!(display("ñ.example/"), "ñ.example");
}

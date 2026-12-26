//! Pages visited, per profile, searchable while the user types.
//!
//! Each profile keeps its pages in rank order, so a search stops at the
//! first `limit` matches instead of ranking everything that matches. Each
//! page also has a signature, a small set of its three-letter pieces: a word
//! the page cannot contain is ruled out by comparing a few bits, without
//! reading its text. Common words end early; rare ones skip almost every page.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Bound;

#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub profile: String,
    pub url: String,
    pub title: String,
    pub visits: i64,
    /// Seconds since 1970.
    pub last_visit: f64,
}

/// Whose pages a read sees.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Scope<'a> {
    /// One profile's pages; "" (a private window) sees none.
    Profile(&'a str),
    /// Every profile's pages: only when the user chose it.
    All,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Completion {
    pub text: String,
    pub url: String,
}

const SIGNATURE_WORDS: usize = 16;
type Signature = [u64; SIGNATURE_WORDS];

/// The signature's bit for three bytes.
fn signature_bit(piece: &[u8]) -> usize {
    let key = u32::from_le_bytes([piece[0], piece[1], piece[2], 0]);
    (key.wrapping_mul(0x9E37_79B1) >> 22) as usize
}

fn sign(signature: &mut Signature, text: &str) {
    for piece in text.as_bytes().windows(3) {
        let bit = signature_bit(piece);
        signature[bit / 64] |= 1 << (bit % 64);
    }
}

struct Page {
    url: String,
    title: String,
    /// Lowercased address and title. None: already lowercase as it is.
    lower_url: Option<Box<str>>,
    lower_title: Option<Box<str>>,
    visits: i64,
    last_visit: f64,
}

fn lowered(text: &str) -> Option<Box<str>> {
    let lower = text.to_lowercase();
    (lower != text).then(|| lower.into_boxed_str())
}

impl Page {
    fn new(url: &str, title: &str, visits: i64, last_visit: f64) -> Self {
        Page {
            lower_url: lowered(url),
            lower_title: lowered(title),
            url: url.to_owned(),
            title: title.to_owned(),
            visits,
            last_visit,
        }
    }

    fn haystack_url(&self) -> &str {
        self.lower_url.as_deref().unwrap_or(&self.url)
    }

    fn haystack_title(&self) -> &str {
        self.lower_title.as_deref().unwrap_or(&self.title)
    }

    fn signature(&self) -> Signature {
        let mut signature = [0; SIGNATURE_WORDS];
        sign(&mut signature, self.haystack_url());
        sign(&mut signature, self.haystack_title());
        signature
    }

    /// Two points a visit and one a day: `visit_count * 2 +
    /// (last_visit - now) / 86400` without the part every page shares.
    fn rank(&self) -> f64 {
        self.visits as f64 * 2.0 + self.last_visit / 86_400.0
    }

    fn contains(&self, word: &str) -> bool {
        self.haystack_url().contains(word) || self.haystack_title().contains(word)
    }
}

/// A typed word, and the signature bits a page containing it must have.
struct Word {
    text: String,
    bits: Vec<(usize, u64)>,
}

impl Word {
    fn new(text: &str) -> Self {
        let mut signature = [0; SIGNATURE_WORDS];
        sign(&mut signature, text);
        let bits = signature.iter().copied().enumerate().filter(|(_, bits)| *bits != 0).collect();
        Word { text: text.to_owned(), bits }
    }

    fn may_be_in(&self, signature: &Signature) -> bool {
        self.bits.iter().all(|(word, bits)| signature[*word] & bits == *bits)
    }
}

/// `a` comes before `b`: higher rank first, then the address, so equal pages
/// always come in the same order.
fn ranks_before(a: &Page, b: &Page) -> std::cmp::Ordering {
    b.rank().total_cmp(&a.rank()).then_with(|| a.url.cmp(&b.url))
}

#[derive(Default)]
struct ProfilePages {
    pages: Vec<Page>,
    by_url: HashMap<String, u32>,
    /// By page number, like `pages`: a page that moves in `order` moves
    /// four bytes, not its signature. Loaded pages are numbered by rank, so
    /// a search still reads them nearly in a row.
    signatures: Vec<Signature>,
    /// Page numbers, best first.
    order: Vec<u32>,
    /// Page numbers by site, named as the user types it.
    sites: BTreeMap<String, Vec<u32>>,
}

impl ProfilePages {
    fn position(&self, page: &Page) -> usize {
        self.order.partition_point(|&other| ranks_before(&self.pages[other as usize], page).is_lt())
    }

    fn place(&mut self, number: u32) {
        let at = self.position(&self.pages[number as usize]);
        self.order.insert(at, number);
    }

    fn take_out(&mut self, number: u32) {
        let at = self.position(&self.pages[number as usize]);
        debug_assert_eq!(self.order[at], number);
        self.order.remove(at);
    }

    fn append(&mut self, page: Page) -> u32 {
        let number = self.pages.len() as u32;
        self.by_url.insert(page.url.clone(), number);
        if let Some(address) = Address::parse(&page.url) {
            self.sites.entry(address.name).or_default().push(number);
        }
        self.signatures.push(page.signature());
        self.pages.push(page);
        number
    }

    fn update(&mut self, number: u32, change: impl FnOnce(&mut Page)) {
        self.take_out(number);
        change(&mut self.pages[number as usize]);
        self.place(number);
    }

    fn set_title(&mut self, number: u32, title: &str) {
        let page = &mut self.pages[number as usize];
        page.title = title.to_owned();
        page.lower_title = lowered(title);
        self.signatures[number as usize] = page.signature();
    }

    /// Pages with every word, best first.
    fn matching<'a>(&'a self, words: &'a [Word]) -> impl Iterator<Item = &'a Page> + 'a {
        self.order
            .iter()
            .map(|&number| number as usize)
            .filter(|&number| words.iter().all(|word| word.may_be_in(&self.signatures[number])))
            .map(|number| &self.pages[number])
            .filter(|page| words.iter().all(|word| page.contains(&word.text)))
    }

    fn entry(&self, profile: &str, page: &Page) -> Entry {
        Entry {
            profile: profile.to_owned(),
            url: page.url.clone(),
            title: page.title.clone(),
            visits: page.visits,
            last_visit: page.last_visit,
        }
    }
}

/// An address split as the command bar completes it.
struct Address {
    /// Host without "www.", with its port.
    name: String,
    /// The site alone: scheme, host, port and "/".
    site: String,
}

impl Address {
    fn parse(url: &str) -> Option<Address> {
        let (scheme, rest) = url.split_once("://")?;
        let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
        let host = authority.rsplit('@').next().unwrap_or(authority).to_lowercase();
        if host.is_empty() {
            return None;
        }
        Some(Address { name: without_www(&host).to_owned(), site: format!("{scheme}://{host}/") })
    }
}

fn without_www(text: &str) -> &str {
    match text.get(..4) {
        Some(start) if start.eq_ignore_ascii_case("www.") => &text[4..],
        _ => text,
    }
}

/// An address as the command bar shows it: no scheme, no "www.", no "/"
/// after the site alone.
pub fn display(url: &str) -> &str {
    let text = url.strip_prefix("https://").or_else(|| url.strip_prefix("http://")).unwrap_or(url);
    let text = without_www(text);
    match text.find('/') {
        Some(slash) if slash + 1 == text.len() => &text[..slash],
        _ => text,
    }
}

#[derive(Default)]
pub struct Index {
    profiles: BTreeMap<String, ProfilePages>,
}

impl Index {
    /// All pages at once, as they come from the disk.
    pub fn build(entries: Vec<Entry>) -> Self {
        let mut loaded: BTreeMap<String, Vec<Page>> = BTreeMap::new();
        for entry in entries {
            let page = Page::new(&entry.url, &entry.title, entry.visits, entry.last_visit);
            loaded.entry(entry.profile).or_default().push(page);
        }
        let mut index = Index::default();
        for (profile, mut pages) in loaded {
            pages.sort_unstable_by(ranks_before);
            let indexed = index.profiles.entry(profile).or_default();
            for page in pages {
                if !indexed.by_url.contains_key(&page.url) {
                    let number = indexed.append(page);
                    indexed.order.push(number);
                }
            }
        }
        index
    }

    pub fn len(&self) -> usize {
        self.profiles.values().map(|profile| profile.pages.len()).sum()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// A visit now. An empty title keeps the one the page has.
    pub fn record(&mut self, profile: &str, url: &str, title: &str, now: f64) {
        let pages = self.profiles.entry(profile.to_owned()).or_default();
        match pages.by_url.get(url).copied() {
            Some(number) => {
                pages.update(number, |page| {
                    page.visits += 1;
                    page.last_visit = now;
                });
                if !title.is_empty() {
                    pages.set_title(number, title);
                }
            }
            None => {
                let number = pages.append(Page::new(url, title, 1, now));
                pages.place(number);
            }
        }
    }

    /// False when nothing changed: no such page, or the same title.
    pub fn set_title(&mut self, profile: &str, url: &str, title: &str) -> bool {
        let Some(pages) = self.profiles.get_mut(profile) else { return false };
        let Some(&number) = pages.by_url.get(url) else { return false };
        if pages.pages[number as usize].title == title {
            return false;
        }
        // The rank does not depend on the title: the page stays in place.
        pages.set_title(number, title);
        true
    }

    /// Pages whose address or title has every word of `query`, best first.
    /// Across profiles a page comes once, from the profile that ranks it best.
    pub fn search(&self, query: &str, scope: Scope, limit: usize) -> Vec<Entry> {
        let words: Vec<Word> = query.to_lowercase().split_whitespace().map(Word::new).collect();
        if words.is_empty() {
            return Vec::new();
        }
        match scope {
            Scope::Profile(profile) => self.profiles.get(profile).map_or_else(Vec::new, |pages| {
                pages.matching(&words).take(limit).map(|page| pages.entry(profile, page)).collect()
            }),
            Scope::All => {
                // A page can repeat in every profile, so each one offers
                // `limit` of its own: enough for `limit` different ones.
                let mut found: Vec<(&str, &ProfilePages, &Page)> = Vec::new();
                for (profile, pages) in &self.profiles {
                    found.extend(
                        pages.matching(&words).take(limit).map(|page| (profile.as_str(), pages, page)),
                    );
                }
                found.sort_by(|a, b| ranks_before(a.2, b.2));
                let mut seen = HashSet::new();
                found
                    .into_iter()
                    .filter(|(_, _, page)| seen.insert(page.url.as_str()))
                    .take(limit)
                    .map(|(profile, pages, page)| pages.entry(profile, page))
                    .collect()
            }
        }
    }

    /// The pages visited last, newest first.
    pub fn recent(&self, scope: Scope, limit: usize) -> Vec<Entry> {
        fn newest(a: &Page, b: &Page) -> std::cmp::Ordering {
            b.last_visit.total_cmp(&a.last_visit).then_with(|| a.url.cmp(&b.url))
        }
        let mut found: Vec<(&str, &ProfilePages, &Page)> = self
            .profiles
            .iter()
            .filter(|(profile, _)| match scope {
                Scope::Profile(wanted) => wanted == profile.as_str(),
                Scope::All => true,
            })
            .flat_map(|(profile, pages)| pages.pages.iter().map(move |page| (profile.as_str(), pages, page)))
            .collect();
        if limit == 0 || found.is_empty() {
            return Vec::new();
        }
        if found.len() > limit {
            found.select_nth_unstable_by(limit - 1, |a, b| newest(a.2, b.2));
            found.truncate(limit);
        }
        found.sort_unstable_by(|a, b| newest(a.2, b.2));
        found.into_iter().map(|(profile, pages, page)| pages.entry(profile, page)).collect()
    }

    /// The address the command bar fills in as the user types, from one
    /// profile's pages. Until a "/" it is the most visited site whose name
    /// starts with `typed`; after it, the most visited page.
    pub fn complete(&self, typed: &str, profile: &str) -> Option<Completion> {
        let typed = typed.to_lowercase();
        if typed.is_empty() || typed.contains(' ') || typed.contains("://") {
            return None;
        }
        let pages = self.profiles.get(profile)?;
        let site = typed.split('/').next().unwrap_or(&typed);
        if typed.contains('/') {
            let page = pages
                .sites
                .get(without_www(site))?
                .iter()
                .map(|&number| &pages.pages[number as usize])
                .filter(|page| {
                    let shown = display(&page.url).to_lowercase();
                    shown.len() > typed.len() && shown.starts_with(typed.as_str())
                })
                .max_by(|a, b| {
                    a.visits
                        .cmp(&b.visits)
                        .then(a.last_visit.total_cmp(&b.last_visit))
                        .then_with(|| b.url.cmp(&a.url))
                })?;
            return Some(Completion { text: display(&page.url).to_owned(), url: page.url.clone() });
        }
        let (name, numbers) = pages
            .sites
            .range::<str, _>((Bound::Excluded(typed.as_str()), Bound::Unbounded))
            .take_while(|(name, _)| name.starts_with(typed.as_str()))
            .max_by(|a, b| pages.visits(a.1).cmp(&pages.visits(b.1)).then_with(|| b.0.cmp(a.0)))?;
        // http or https, with or without "www.": as the most visited page has it.
        let most = numbers.iter().map(|&number| &pages.pages[number as usize]).max_by(|a, b| {
            a.visits
                .cmp(&b.visits)
                .then(a.last_visit.total_cmp(&b.last_visit))
                .then_with(|| b.url.cmp(&a.url))
        })?;
        Some(Completion { text: name.clone(), url: Address::parse(&most.url)?.site })
    }

    /// One page as the profile's index knows it.
    pub fn entry(&self, url: &str, profile: &str) -> Option<Entry> {
        let pages = self.profiles.get(profile)?;
        pages.by_url.get(url).map(|&number| pages.entry(profile, &pages.pages[number as usize]))
    }
}

impl ProfilePages {
    fn visits(&self, numbers: &[u32]) -> i64 {
        numbers.iter().map(|&number| self.pages[number as usize].visits).sum()
    }
}

use std::path::{Path, PathBuf};
use std::process::Command;
use sydora_core::history::History;
use sydora_core::index::Scope;

const DEFAULT: Scope = Scope::Profile("Default");

/// A file of its own, removed at the end.
struct File(PathBuf);
impl File {
    fn new(name: &str) -> File {
        let path = std::env::temp_dir().join(format!("sydora-core-{}-{name}.sqlite", std::process::id()));
        let file = File(path);
        file.sql(
            "PRAGMA journal_mode = WAL;
             CREATE TABLE profile_visits (profile TEXT NOT NULL, url TEXT NOT NULL, title TEXT NOT NULL DEFAULT '',
               visit_count INTEGER NOT NULL DEFAULT 0, last_visit REAL NOT NULL, PRIMARY KEY (profile, url));",
        );
        file
    }
    /// Another program on the same file, as the app's own connection is.
    fn sql(&self, sql: &str) -> String {
        let output = Command::new("/usr/bin/sqlite3").arg(&self.0).arg(sql).output().expect("sqlite3");
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    }
    fn open(&self) -> History {
        History::open(self.0.clone()).unwrap()
    }
}
impl Drop for File {
    fn drop(&mut self) {
        for end in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{end}", self.0.display()));
        }
    }
}

#[test]
fn what_is_recorded_is_found_at_once_and_after_a_restart() {
    let file = File::new("restart");
    {
        let history = file.open();
        // Before the file has been read: these wait for it, in order.
        history.record("Default", "https://a.example/", "First", 10.0);
        history.record("Default", "https://a.example/", "", 20.0);
        history.set_title("Default", "https://a.example/", "Ünïcode title");
        history.set_title("Default", "https://unknown.example/", "Never visited");
        let found = history.entry("https://a.example/", "Default").unwrap();
        assert_eq!((found.title.as_str(), found.visits, found.last_visit), ("Ünïcode title", 2, 20.0));
    }
    let found = file.open().entry("https://a.example/", "Default").unwrap();
    assert_eq!((found.title.as_str(), found.visits, found.last_visit), ("Ünïcode title", 2, 20.0));
    assert_eq!(file.sql("SELECT count(*) FROM profile_visits"), "1");
}

#[test]
fn a_flush_puts_everything_on_disk() {
    let file = File::new("flush");
    let history = file.open();
    for number in 0..1_500 {
        history.record("Default", &format!("https://a.example/{number}"), "T", f64::from(number));
        history.set_title("Default", "https://a.example/0", &format!("({number}) Inbox"));
    }
    history.flush();
    assert_eq!(file.sql("SELECT count(*) FROM profile_visits"), "1500");
    assert_eq!(
        file.sql("SELECT title FROM profile_visits WHERE url = 'https://a.example/0'"),
        "(1499) Inbox"
    );
    assert_eq!(history.lost_writes(), 0);
}

#[test]
fn a_reload_brings_what_the_app_wrote_and_keeps_new_visits() {
    let file = File::new("reload");
    let history = file.open();
    history.record("Default", "https://before.example/", "", 1.0);
    history.flush();
    file.sql("INSERT INTO profile_visits VALUES ('Default', 'https://imported.example/', 'Imported', 7, 5)");
    history.record("Default", "https://queued.example/", "", 2.0);
    history.reload();
    history.record("Default", "https://during.example/", "", 3.0);
    history.record("Default", "https://during.example/", "", 4.0);
    assert_eq!(history.search("example", DEFAULT, 8).len(), 4);
    assert_eq!(history.entry("https://during.example/", "Default").unwrap().visits, 2);
    assert_eq!(history.entry("https://queued.example/", "Default").unwrap().visits, 1);
    history.flush();
    assert_eq!(file.sql("SELECT visit_count FROM profile_visits WHERE url = 'https://during.example/'"), "2");
}

#[test]
fn a_write_the_disk_refuses_is_counted_and_the_index_goes_on() {
    let file = File::new("refused");
    let history = file.open();
    history.record("Default", "https://kept.example/", "", 1.0);
    history.flush();
    file.sql("ALTER TABLE profile_visits RENAME TO gone");
    history.record("Default", "https://lost.example/", "", 2.0);
    history.flush();
    assert_eq!(history.lost_writes(), 1);
    assert_eq!(history.search("example", DEFAULT, 8).len(), 2);
}

#[test]
fn a_file_that_is_not_there_answers_nothing_and_creates_nothing() {
    let path = Path::new("/nonexistent/sydora/History.sqlite");
    let history = History::open(path.to_owned()).unwrap();
    assert!(history.search("a", Scope::All, 8).is_empty());
    assert!(history.complete("a", "Default").is_none());
}

#[test]
fn threads_share_it() {
    let file = File::new("threads");
    let history = file.open();
    std::thread::scope(|scope| {
        for thread in 0..4 {
            let history = &history;
            scope.spawn(move || {
                for number in 0..300 {
                    history.record(
                        "Default",
                        &format!("https://t{thread}.example/{number}"),
                        "",
                        f64::from(number),
                    );
                    history.search("example", DEFAULT, 8);
                }
            });
        }
    });
    history.flush();
    assert_eq!(file.sql("SELECT count(*) FROM profile_visits"), "1200");
}

#[test]
fn a_visit_between_two_reads_counts_once() {
    let file = File::new("two-reads");
    let history = file.open();
    for round in 0..50 {
        history.reload();
        history.record("Default", &format!("https://twice.example/{round}"), "", 1.0);
        history.reload();
        let entry = history.entry(&format!("https://twice.example/{round}"), "Default");
        assert_eq!(entry.map(|entry| entry.visits), Some(1));
    }
}

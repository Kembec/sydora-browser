//! The pages on disk: `profile_visits` of History.sqlite. The schema and its
//! migrations stay with the app (Model/History.swift), which has them ready
//! before the store opens the file.

use crate::index::Entry;
use crate::sqlite::{Connection, Value};
use std::path::Path;

#[derive(Clone, Debug, PartialEq)]
pub enum Write {
    Visit { profile: String, url: String, title: String, at: f64 },
    Title { profile: String, url: String, title: String },
}

pub struct Store(Connection);

impl Store {
    pub fn open(path: &Path) -> Result<Store, String> {
        let connection = Connection::open(path)?;
        connection.execute(c"PRAGMA synchronous = NORMAL")?;
        Ok(Store(connection))
    }

    pub fn load(&self) -> Result<Vec<Entry>, String> {
        let mut rows =
            self.0.prepare(c"SELECT profile, url, title, visit_count, last_visit FROM profile_visits")?;
        let mut entries = Vec::new();
        while rows.next()? {
            entries.push(Entry {
                profile: rows.text(0),
                url: rows.text(1),
                title: rows.text(2),
                visits: rows.integer(3),
                last_visit: rows.real(4),
            });
        }
        Ok(entries)
    }

    /// All of `writes` or none, in one transaction.
    pub fn write(&self, writes: &[Write]) -> Result<(), String> {
        self.0.execute(c"BEGIN IMMEDIATE")?;
        let result = self.write_each(writes).and_then(|()| self.0.execute(c"COMMIT"));
        if result.is_err() {
            // Fails when SQLite already rolled back, which is as good.
            let _ = self.0.execute(c"ROLLBACK");
        }
        result
    }

    fn write_each(&self, writes: &[Write]) -> Result<(), String> {
        let mut visit = self.0.prepare(
            c"INSERT INTO profile_visits (profile, url, title, visit_count, last_visit) VALUES (?1, ?2, ?3, 1, ?4)
              ON CONFLICT(profile, url) DO UPDATE SET visit_count = visit_count + 1, last_visit = ?4,
                title = CASE WHEN ?3 = '' THEN title ELSE ?3 END",
        )?;
        let mut retitle =
            self.0.prepare(c"UPDATE profile_visits SET title = ?3 WHERE profile = ?1 AND url = ?2")?;
        for (number, write) in writes.iter().enumerate() {
            match write {
                Write::Visit { profile, url, title, at } => {
                    visit.run(&[
                        Value::Text(profile),
                        Value::Text(url),
                        Value::Text(title),
                        Value::Real(*at),
                    ])?;
                }
                Write::Title { profile, url, title } => {
                    // A title that the same batch replaces is never written.
                    let replaced = writes[number + 1..].iter().any(|later| {
                        matches!(later, Write::Title { profile: p, url: u, .. } if p == profile && u == url)
                    });
                    if !replaced {
                        retitle.run(&[Value::Text(profile), Value::Text(url), Value::Text(title)])?;
                    }
                }
            }
        }
        Ok(())
    }
}

//! The command bar's history: the index in memory, answered on the caller's
//! thread, and the disk behind it, on a thread of its own. A visit or a title
//! is in the index before the call returns and on disk a moment later.

use crate::index::{Completion, Entry, Index, Scope};
use crate::store::{Store, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Writes this close together share one transaction.
const GATHER: Duration = Duration::from_millis(250);
/// At most this many in one transaction.
const BATCH: usize = 512;
/// A batch the disk refuses is tried this often, then given up and counted.
const ATTEMPTS: u32 = 3;

enum Job {
    Write(Write),
    /// Read the file again: the app changed it (an import, a migration).
    Reload,
    /// Answered once everything before it is on disk.
    Flush(Sender<()>),
    Stop,
}

struct State {
    index: Index,
    /// Reads being waited for: the first one, or after an import.
    loading: u32,
    /// Made while loading, by number; what the file has comes first.
    pending: Vec<(u64, Write)>,
    /// Writes handed to the worker so far.
    sent: u64,
}

struct Shared {
    state: Mutex<State>,
    loaded: Condvar,
    lost: AtomicU64,
}

impl Shared {
    /// The state is whole between any two statements that can panic, so a
    /// panic elsewhere does not take the history down.
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn lock_loaded(&self) -> MutexGuard<'_, State> {
        let mut state = self.lock();
        while state.loading > 0 {
            state = self.loaded.wait(state).unwrap_or_else(|poisoned| poisoned.into_inner());
        }
        state
    }
}

pub struct History {
    shared: Arc<Shared>,
    jobs: Sender<Job>,
    writer: Option<JoinHandle<()>>,
}

impl History {
    /// Returns at once; the file is read on the store's thread, and the
    /// first question waits for it.
    pub fn open(path: PathBuf) -> std::io::Result<History> {
        let shared = Arc::new(Shared {
            state: Mutex::new(State { index: Index::default(), loading: 1, pending: Vec::new(), sent: 0 }),
            loaded: Condvar::new(),
            lost: AtomicU64::new(0),
        });
        let (jobs, received) = channel();
        let worker = Worker { shared: shared.clone(), path, store: None, saved: 0 };
        let writer =
            std::thread::Builder::new().name("sydora.history".into()).spawn(move || worker.run(received))?;
        Ok(History { shared, jobs, writer: Some(writer) })
    }

    pub fn record(&self, profile: &str, url: &str, title: &str, at: f64) {
        self.write(Write::Visit { profile: profile.into(), url: url.into(), title: title.into(), at });
    }

    pub fn set_title(&self, profile: &str, url: &str, title: &str) {
        self.write(Write::Title { profile: profile.into(), url: url.into(), title: title.into() });
    }

    fn write(&self, write: Write) {
        // Sent under the lock: the disk gets the writes in the index's order.
        let mut state = self.shared.lock();
        if state.loading > 0 {
            let number = state.sent + 1;
            state.pending.push((number, write.clone()));
        } else if !apply(&mut state.index, &write) {
            return; // the same title again, or a page that is not kept
        }
        state.sent += 1;
        let _ = self.jobs.send(Job::Write(write));
    }

    pub fn search(&self, query: &str, scope: Scope, limit: usize) -> Vec<Entry> {
        self.shared.lock_loaded().index.search(query, scope, limit)
    }

    pub fn recent(&self, scope: Scope, limit: usize) -> Vec<Entry> {
        self.shared.lock_loaded().index.recent(scope, limit)
    }

    pub fn complete(&self, typed: &str, profile: &str) -> Option<Completion> {
        self.shared.lock_loaded().index.complete(typed, profile)
    }

    pub fn entry(&self, url: &str, profile: &str) -> Option<Entry> {
        self.shared.lock_loaded().index.entry(url, profile)
    }

    /// Waits until everything recorded so far is on disk.
    pub fn flush(&self) {
        let (done, wait) = channel();
        if self.jobs.send(Job::Flush(done)).is_ok() {
            let _ = wait.recv();
        }
    }

    /// The app changed the file itself; read it again.
    pub fn reload(&self) {
        let mut state = self.shared.lock();
        state.loading += 1;
        if self.jobs.send(Job::Reload).is_err() {
            state.loading -= 1;
        }
    }

    /// Visits and titles the disk refused for good.
    pub fn lost_writes(&self) -> u64 {
        self.shared.lost.load(Ordering::Relaxed)
    }
}

impl Drop for History {
    fn drop(&mut self) {
        let _ = self.jobs.send(Job::Stop);
        if let Some(writer) = self.writer.take() {
            let _ = writer.join();
        }
    }
}

/// False when it changed nothing.
fn apply(index: &mut Index, write: &Write) -> bool {
    match write {
        Write::Visit { profile, url, title, at } => {
            index.record(profile, url, title, *at);
            true
        }
        Write::Title { profile, url, title } => index.set_title(profile, url, title),
    }
}

struct Worker {
    shared: Arc<Shared>,
    path: PathBuf,
    store: Option<Store>,
    /// Writes taken from the queue and tried on disk so far.
    saved: u64,
}

impl Worker {
    fn run(mut self, jobs: Receiver<Job>) {
        self.load();
        let mut batch: Vec<Write> = Vec::new();
        let mut deadline: Option<Instant> = None;
        loop {
            let job = match deadline {
                None => jobs.recv().map_err(|_| RecvTimeoutError::Disconnected),
                Some(at) => jobs.recv_timeout(at.saturating_duration_since(Instant::now())),
            };
            match job {
                Ok(Job::Write(write)) => {
                    batch.push(write);
                    deadline.get_or_insert_with(|| Instant::now() + GATHER);
                    if batch.len() < BATCH {
                        continue;
                    }
                    self.save(&mut batch);
                }
                Ok(Job::Flush(done)) => {
                    self.save(&mut batch);
                    let _ = done.send(());
                }
                Ok(Job::Reload) => {
                    self.save(&mut batch);
                    self.load();
                }
                Err(RecvTimeoutError::Timeout) => self.save(&mut batch),
                Ok(Job::Stop) | Err(RecvTimeoutError::Disconnected) => {
                    self.save(&mut batch);
                    return;
                }
            }
            deadline = None;
        }
    }

    fn store(&mut self) -> Result<&Store, String> {
        if self.store.is_none() {
            self.store = Some(Store::open(&self.path)?);
        }
        Ok(self.store.as_ref().expect("opened above"))
    }

    fn save(&mut self, batch: &mut Vec<Write>) {
        if batch.is_empty() {
            return;
        }
        let saved = (0..ATTEMPTS).any(|_| self.store().and_then(|store| store.write(batch)).is_ok());
        if !saved {
            self.shared.lost.fetch_add(batch.len() as u64, Ordering::Relaxed);
        }
        self.saved += batch.len() as u64;
        batch.clear();
    }

    fn load(&mut self) {
        // Built outside the lock: visits keep being recorded meanwhile. A
        // file that cannot be read leaves the pages known so far.
        // A panic here must not leave the questions waiting forever.
        let built =
            catch_unwind(AssertUnwindSafe(|| self.store().and_then(|store| store.load()).map(Index::build)))
                .unwrap_or_else(|_| Err("could not build the index".into()));
        let mut state = self.shared.lock();
        if let Ok(index) = built {
            state.index = index;
            // Two reads in a row: the second already has what the first missed.
            let saved = self.saved;
            state.pending.retain(|(number, _)| *number > saved);
        }
        state.loading -= 1;
        if state.loading == 0 {
            // They go on once the lock is released, with the visits below.
            self.shared.loaded.notify_all();
            let State { index, pending, .. } = &mut *state;
            for (_, write) in pending.drain(..) {
                apply(index, &write);
            }
        }
    }
}

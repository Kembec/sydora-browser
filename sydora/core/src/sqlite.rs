//! The little of SQLite the store needs, over the system's library. The only
//! `unsafe` outside [`crate::ffi`]: each block passes pointers that live
//! longer than the call.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

#[repr(C)]
struct Sqlite3 {
    _private: [u8; 0],
}
#[repr(C)]
struct Sqlite3Stmt {
    _private: [u8; 0],
}

const OK: c_int = 0;
const ROW: c_int = 100;
const DONE: c_int = 101;
const OPEN_READWRITE: c_int = 2;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(name: *const c_char, db: *mut *mut Sqlite3, flags: c_int, vfs: *const c_char)
        -> c_int;
    fn sqlite3_close(db: *mut Sqlite3) -> c_int;
    fn sqlite3_busy_timeout(db: *mut Sqlite3, ms: c_int) -> c_int;
    fn sqlite3_errmsg(db: *mut Sqlite3) -> *const c_char;
    fn sqlite3_exec(
        db: *mut Sqlite3,
        sql: *const c_char,
        callback: *const c_void,
        context: *mut c_void,
        error: *mut *mut c_char,
    ) -> c_int;
    fn sqlite3_prepare_v2(
        db: *mut Sqlite3,
        sql: *const c_char,
        length: c_int,
        statement: *mut *mut Sqlite3Stmt,
        tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_finalize(statement: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_reset(statement: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_step(statement: *mut Sqlite3Stmt) -> c_int;
    fn sqlite3_bind_text(
        statement: *mut Sqlite3Stmt,
        position: c_int,
        text: *const c_char,
        length: c_int,
        destructor: isize,
    ) -> c_int;
    fn sqlite3_bind_double(statement: *mut Sqlite3Stmt, position: c_int, value: f64) -> c_int;
    fn sqlite3_column_text(statement: *mut Sqlite3Stmt, column: c_int) -> *const u8;
    fn sqlite3_column_bytes(statement: *mut Sqlite3Stmt, column: c_int) -> c_int;
    fn sqlite3_column_int64(statement: *mut Sqlite3Stmt, column: c_int) -> i64;
    fn sqlite3_column_double(statement: *mut Sqlite3Stmt, column: c_int) -> f64;
}

/// SQLite copies the text before the call returns.
const TRANSIENT: isize = -1;

pub struct Connection(*mut Sqlite3);

// SAFETY: a connection is used by the thread that owns it, one at a time.
unsafe impl Send for Connection {}

impl Connection {
    pub fn open(path: &Path) -> Result<Connection, String> {
        let name = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|error| error.to_string())?;
        let mut db = ptr::null_mut();
        // SAFETY: `name` ends in NUL and `db` receives the handle, also on failure.
        let result = unsafe { sqlite3_open_v2(name.as_ptr(), &mut db, OPEN_READWRITE, ptr::null()) };
        let connection = Connection(db);
        if result != OK {
            return Err(connection.error());
        }
        // SAFETY: `db` is open.
        unsafe { sqlite3_busy_timeout(db, 5_000) };
        Ok(connection)
    }

    /// SQLite's message for the last failure: its own words, no values.
    fn error(&self) -> String {
        if self.0.is_null() {
            return "out of memory".into();
        }
        // SAFETY: the handle is valid; the message is copied at once.
        unsafe { CStr::from_ptr(sqlite3_errmsg(self.0)) }.to_string_lossy().into_owned()
    }

    pub fn execute(&self, sql: &CStr) -> Result<(), String> {
        // SAFETY: an open handle and a NUL-terminated statement.
        let result =
            unsafe { sqlite3_exec(self.0, sql.as_ptr(), ptr::null(), ptr::null_mut(), ptr::null_mut()) };
        if result == OK {
            Ok(())
        } else {
            Err(self.error())
        }
    }

    pub fn prepare(&self, sql: &CStr) -> Result<Statement<'_>, String> {
        let mut statement = ptr::null_mut();
        // SAFETY: as above; `statement` receives the handle.
        let result = unsafe { sqlite3_prepare_v2(self.0, sql.as_ptr(), -1, &mut statement, ptr::null_mut()) };
        if result == OK {
            Ok(Statement { raw: statement, connection: self })
        } else {
            Err(self.error())
        }
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        // SAFETY: statements borrow the connection, so none is left; null is allowed.
        unsafe { sqlite3_close(self.0) };
    }
}

pub enum Value<'a> {
    Text(&'a str),
    Real(f64),
}

pub struct Statement<'a> {
    raw: *mut Sqlite3Stmt,
    connection: &'a Connection,
}

impl Statement<'_> {
    /// Runs the statement to its end with `values`.
    pub fn run(&mut self, values: &[Value]) -> Result<(), String> {
        for (position, value) in (1..).zip(values) {
            // SAFETY: the statement is valid and reset; the text is copied (TRANSIENT).
            let result = unsafe {
                match value {
                    Value::Text(text) => sqlite3_bind_text(
                        self.raw,
                        position,
                        text.as_ptr().cast(),
                        text.len() as c_int,
                        TRANSIENT,
                    ),
                    Value::Real(value) => sqlite3_bind_double(self.raw, position, *value),
                }
            };
            if result != OK {
                return Err(self.connection.error());
            }
        }
        // SAFETY: a valid statement, stepped once and reset for its next use.
        let result = unsafe { sqlite3_step(self.raw) };
        let outcome = if result == DONE || result == ROW { Ok(()) } else { Err(self.connection.error()) };
        unsafe { sqlite3_reset(self.raw) };
        outcome
    }

    /// The next row; false after the last one.
    pub fn next(&mut self) -> Result<bool, String> {
        // SAFETY: a valid statement.
        match unsafe { sqlite3_step(self.raw) } {
            ROW => Ok(true),
            DONE => Ok(false),
            _ => Err(self.connection.error()),
        }
    }

    pub fn text(&self, column: c_int) -> String {
        // SAFETY: called on a row; the bytes are valid until the next step
        // and copied here. Text first, then its length, as SQLite asks.
        unsafe {
            let bytes = sqlite3_column_text(self.raw, column);
            if bytes.is_null() {
                return String::new();
            }
            let length = sqlite3_column_bytes(self.raw, column) as usize;
            String::from_utf8_lossy(std::slice::from_raw_parts(bytes, length)).into_owned()
        }
    }

    pub fn integer(&self, column: c_int) -> i64 {
        // SAFETY: called on a row.
        unsafe { sqlite3_column_int64(self.raw, column) }
    }

    pub fn real(&self, column: c_int) -> f64 {
        // SAFETY: called on a row.
        unsafe { sqlite3_column_double(self.raw, column) }
    }
}

impl Drop for Statement<'_> {
    fn drop(&mut self) {
        // SAFETY: finalized once; null is allowed.
        unsafe { sqlite3_finalize(self.raw) };
    }
}

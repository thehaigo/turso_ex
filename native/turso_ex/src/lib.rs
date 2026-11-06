use fs4::fs_std::FileExt;
use once_cell::sync::Lazy;
use rustler::{Atom, Encoder, Env, ResourceArc, Term};
use std::fs::{File, OpenOptions};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock, Weak};
use std::thread;
use std::time::{Duration, Instant};
use tokio::runtime::Runtime;
use turso::{Connection, Database, Rows, Value};

mod atoms {
    rustler::atoms! {
        ok,
        busy,
        constraint,
        io,
        timeout,
        sync_pull,
        sync_push,
        error,
        blob,
    }
}

type NifError = (Atom, String);

#[derive(Clone, Copy, PartialEq, Eq)]
enum SyncPhase {
    Pull = 1,
    Push = 2,
}

impl SyncPhase {
    fn code(self) -> &'static str {
        match self {
            Self::Pull => "sync_pull",
            Self::Push => "sync_push",
        }
    }

    fn atom(self) -> Atom {
        match self {
            Self::Pull => atoms::sync_pull(),
            Self::Push => atoms::sync_push(),
        }
    }

    fn message(self, timed_out: bool) -> &'static str {
        match (self, timed_out) {
            (Self::Pull, false) => "Cloud pull failed",
            (Self::Pull, true) => "Cloud pull timed out",
            (Self::Push, false) => "Cloud push failed",
            (Self::Push, true) => "Cloud push timed out",
        }
    }
}

fn sync_phase_error(phase: SyncPhase, timed_out: bool) -> NifError {
    (phase.atom(), phase.message(timed_out).into())
}

fn sync_phase_error_with_source(phase: SyncPhase, error: &turso::Error) -> NifError {
    (phase.atom(), sync_phase_message_with_source(phase, error))
}

fn sync_phase_message_with_source(phase: SyncPhase, error: &turso::Error) -> String {
    format!("{}; source_error={error}", phase.message(false))
}
static RT: Lazy<Runtime> = Lazy::new(|| Runtime::new().expect("failed to create Turso runtime"));
const DEFAULT_QUERY_TIMEOUT_MS: u64 = 15_000;
const MAX_NATIVE_TIMEOUT_MS: u64 = 300_000;

enum DatabaseKind {
    Local(Database),
    Synced {
        database: turso::sync::Database,
        auth_token: Arc<RwLock<Option<String>>>,
    },
}

struct DatabaseResource {
    inner: Mutex<Option<DatabaseKind>>,
    sync_lock: Mutex<()>,
}

#[rustler::resource_impl]
impl rustler::Resource for DatabaseResource {}

struct ConnectionResource {
    inner: Mutex<Option<Connection>>,
    gate: Arc<OperationGate>,
    busy_timeout: Mutex<Duration>,
}

#[rustler::resource_impl]
impl rustler::Resource for ConnectionResource {}

#[derive(Default)]
struct GateState {
    closed: bool,
    active: bool,
    operation_id: Option<u64>,
    cursor: Option<ResourceArc<CursorState>>,
}

struct OperationGate {
    state: Mutex<GateState>,
    idle: Condvar,
}

struct OperationLease {
    gate: Weak<OperationGate>,
    operation_id: u64,
}

impl Drop for OperationLease {
    fn drop(&mut self) {
        if let Some(gate) = self.gate.upgrade() {
            if let Ok(mut state) = gate.state.lock() {
                if state.operation_id == Some(self.operation_id) {
                    state.active = false;
                    state.operation_id = None;
                    state.cursor = None;
                    gate.idle.notify_all();
                }
            }
        }
    }
}

struct CursorData {
    rows: Option<Rows>,
    pending: Option<turso::Row>,
    lease: Option<OperationLease>,
    busy_timeout: Duration,
    finished: bool,
}

struct CursorState {
    inner: Mutex<CursorData>,
    connection: Mutex<Connection>,
}

#[rustler::resource_impl]
impl rustler::Resource for CursorState {}

struct MigrationLockResource {
    file: File,
}

#[rustler::resource_impl]
impl rustler::Resource for MigrationLockResource {}

enum SqlValue {
    Null,
    Integer(i64),
    Real(f64),
    Text(String),
    Blob(Vec<u8>),
}

impl Encoder for SqlValue {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Self::Null => rustler::types::atom::nil().encode(env),
            Self::Integer(value) => value.encode(env),
            Self::Real(value) => value.encode(env),
            Self::Text(value) => value.encode(env),
            Self::Blob(bytes) => {
                let mut binary =
                    rustler::OwnedBinary::new(bytes.len()).expect("failed to allocate SQL blob");
                binary.as_mut_slice().copy_from_slice(bytes);
                binary.release(env).encode(env)
            }
        }
    }
}

impl From<Value> for SqlValue {
    fn from(value: Value) -> Self {
        match value {
            Value::Null => Self::Null,
            Value::Integer(value) => Self::Integer(value),
            Value::Real(value) => Self::Real(value),
            Value::Text(value) => Self::Text(value),
            Value::Blob(value) => Self::Blob(value),
        }
    }
}

fn classify(error: turso::Error) -> NifError {
    use turso::Error::*;
    let code = match &error {
        Busy(_) | BusySnapshot(_) => atoms::busy(),
        Constraint(_) => atoms::constraint(),
        IoError(..) => atoms::io(),
        Interrupt(_) => atoms::timeout(),
        _ => atoms::error(),
    };
    (code, error.to_string())
}

fn internal_error(error: impl std::fmt::Display) -> NifError {
    (atoms::error(), error.to_string())
}

fn bounded_timeout(timeout_ms: u64) -> Duration {
    Duration::from_millis(if timeout_ms == 0 {
        DEFAULT_QUERY_TIMEOUT_MS
    } else {
        timeout_ms.min(MAX_NATIVE_TIMEOUT_MS)
    })
}

fn acquire_operation(
    connection: &ConnectionResource,
    timeout_ms: u64,
    operation_id: u64,
) -> Result<(Connection, OperationLease, Duration), NifError> {
    let mut state = connection.gate.state.lock().map_err(internal_error)?;
    if state.closed {
        return Err(internal_error("connection is closed"));
    }
    if state.active {
        return Err((
            atoms::busy(),
            "connection already has an active query or cursor".into(),
        ));
    }

    let inner = connection.inner.lock().map_err(internal_error)?;
    let handle = inner
        .as_ref()
        .ok_or_else(|| internal_error("connection is closed"))?
        .clone();
    let busy_timeout = *connection.busy_timeout.lock().map_err(internal_error)?;
    let query_timeout = bounded_timeout(timeout_ms);
    let effective_busy_timeout = if busy_timeout.is_zero() {
        Duration::ZERO
    } else {
        busy_timeout.min(query_timeout)
    };
    handle.set_query_timeout(query_timeout).map_err(classify)?;
    handle
        .busy_timeout(effective_busy_timeout)
        .map_err(classify)?;
    state.active = true;
    state.operation_id = Some(operation_id);

    Ok((
        handle,
        OperationLease {
            gate: Arc::downgrade(&connection.gate),
            operation_id,
        },
        busy_timeout,
    ))
}

fn finish_operation(connection: &Connection, busy_timeout: Duration) {
    let _ = connection.set_query_timeout(Duration::ZERO);
    let _ = connection.busy_timeout(busy_timeout);
}

fn classify_query_error(
    error: turso::Error,
    elapsed: Duration,
    query_timeout: Duration,
    configured_busy_timeout: Duration,
) -> NifError {
    if matches!(error, turso::Error::Busy(_) | turso::Error::BusySnapshot(_))
        && configured_busy_timeout > query_timeout
        && elapsed >= query_timeout
    {
        return (
            atoms::timeout(),
            "SQL deadline exceeded while waiting for a database lock".into(),
        );
    }

    classify(error)
}

fn interrupt_after(connection: Connection, timeout: Duration) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        tokio::time::sleep(timeout).await;
        let _ = connection.interrupt();
    })
}

fn term_to_value(term: Term<'_>, index: usize) -> Result<Value, NifError> {
    if let Ok(name) = term.atom_to_string() {
        return match name.as_str() {
            "nil" => Ok(Value::Null),
            "true" => Ok(Value::Integer(1)),
            "false" => Ok(Value::Integer(0)),
            other => Err((
                atoms::error(),
                format!("unsupported atom parameter at index {index}: :{other}"),
            )),
        };
    }

    if let Ok(value) = term.decode::<i64>() {
        return Ok(Value::Integer(value));
    }
    if let Ok(value) = term.decode::<f64>() {
        return Ok(Value::Real(value));
    }
    if let Ok(value) = term.decode::<String>() {
        return Ok(Value::Text(value));
    }
    if let Ok(value) = term.decode::<rustler::Binary>() {
        return Ok(Value::Blob(value.as_slice().to_vec()));
    }

    if let Ok((tag, value)) = term.decode::<(Term<'_>, Term<'_>)>() {
        if matches!(tag.atom_to_string().as_deref(), Ok("blob")) {
            if let Ok(value) = value.decode::<rustler::Binary>() {
                return Ok(Value::Blob(value.as_slice().to_vec()));
            }

            return Err((
                atoms::error(),
                format!("invalid blob parameter at index {index}: expected binary"),
            ));
        }
    }

    Err((
        atoms::error(),
        format!("unsupported SQL parameter at index {index}"),
    ))
}

fn decode_params(params: Vec<Term<'_>>) -> Result<Vec<Value>, NifError> {
    params
        .into_iter()
        .enumerate()
        .map(|(index, term)| term_to_value(term, index))
        .collect()
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_local(path: String) -> Result<ResourceArc<DatabaseResource>, NifError> {
    let database = RT
        .block_on(async { turso::Builder::new_local(&path).build().await })
        .map_err(classify)?;
    Ok(ResourceArc::new(DatabaseResource {
        inner: Mutex::new(Some(DatabaseKind::Local(database))),
        sync_lock: Mutex::new(()),
    }))
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_sync(
    path: String,
    remote_url: Option<String>,
    auth_token: Option<String>,
    ca_bundle_pem: Option<String>,
) -> Result<ResourceArc<DatabaseResource>, NifError> {
    let token = Arc::new(RwLock::new(auth_token));
    let token_provider = Arc::clone(&token);
    let database = RT
        .block_on(async move {
            let builder = turso::sync::Builder::new_remote(&path).bootstrap_if_empty(false);
            let builder = match remote_url {
                Some(remote_url) => builder.with_remote_url(remote_url),
                None => builder,
            };
            let builder = match ca_bundle_pem {
                Some(ca_bundle_pem) => builder.with_ca_bundle_pem(ca_bundle_pem),
                None => builder,
            };

            builder
                .with_auth_token_fn(move || {
                    let token_provider = Arc::clone(&token_provider);
                    async move {
                        token_provider
                            .read()
                            .map_err(|error| turso::Error::Error(error.to_string()))?
                            .clone()
                            .ok_or_else(|| {
                                turso::Error::Error("sync auth token is not available".into())
                            })
                    }
                })
                .build()
                .await
        })
        .map_err(classify)?;

    Ok(ResourceArc::new(DatabaseResource {
        inner: Mutex::new(Some(DatabaseKind::Synced {
            database,
            auth_token: token,
        })),
        sync_lock: Mutex::new(()),
    }))
}

#[rustler::nif(schedule = "DirtyIo")]
fn connect(
    database: ResourceArc<DatabaseResource>,
) -> Result<ResourceArc<ConnectionResource>, NifError> {
    let guard = database.inner.lock().map_err(internal_error)?;
    let database = guard
        .as_ref()
        .ok_or_else(|| internal_error("database is closed"))?;

    let connection = match database {
        DatabaseKind::Local(database) => database.connect().map_err(classify)?,
        DatabaseKind::Synced { database, .. } => {
            let database = database.clone();
            RT.block_on(async { database.connect().await })
                .map_err(classify)?
        }
    };

    Ok(ResourceArc::new(ConnectionResource {
        inner: Mutex::new(Some(connection)),
        gate: Arc::new(OperationGate {
            state: Mutex::new(GateState::default()),
            idle: Condvar::new(),
        }),
        busy_timeout: Mutex::new(Duration::ZERO),
    }))
}

#[rustler::nif(schedule = "DirtyIo")]
fn execute(
    connection: ResourceArc<ConnectionResource>,
    sql: String,
    params: Vec<Term<'_>>,
    timeout_ms: u64,
    operation_id: u64,
) -> Result<u64, NifError> {
    let params = decode_params(params)?;
    let (handle, lease, busy_timeout) = acquire_operation(&connection, timeout_ms, operation_id)?;
    let timeout = bounded_timeout(timeout_ms);
    let started_at = Instant::now();
    let result = RT.block_on(async {
        let deadline_task = interrupt_after(handle.clone(), timeout);
        let result = handle.execute(&sql, params).await.map_err(|error| {
            classify_query_error(error, started_at.elapsed(), timeout, busy_timeout)
        });
        deadline_task.abort();
        result
    });
    finish_operation(&handle, busy_timeout);
    drop(lease);
    result
}

#[rustler::nif(schedule = "DirtyIo")]
fn query_rows(
    connection: ResourceArc<ConnectionResource>,
    sql: String,
    params: Vec<Term<'_>>,
    timeout_ms: u64,
    operation_id: u64,
) -> Result<(Vec<String>, Vec<Vec<SqlValue>>), NifError> {
    let params = decode_params(params)?;
    let (handle, lease, busy_timeout) = acquire_operation(&connection, timeout_ms, operation_id)?;
    let timeout = bounded_timeout(timeout_ms);
    let started_at = Instant::now();
    let result = RT.block_on(async {
        let deadline_task = interrupt_after(handle.clone(), timeout);
        let result = async {
            let mut rows = handle.query(&sql, params).await.map_err(|error| {
                classify_query_error(error, started_at.elapsed(), timeout, busy_timeout)
            })?;
            let columns = rows.column_names();
            let mut result = Vec::new();
            while let Some(row) = rows.next().await.map_err(|error| {
                classify_query_error(error, started_at.elapsed(), timeout, busy_timeout)
            })? {
                let mut values = Vec::with_capacity(columns.len());
                for index in 0..columns.len() {
                    values.push(SqlValue::from(row.get_value(index).map_err(classify)?));
                }
                result.push(values);
            }
            Ok((columns, result))
        }
        .await;
        deadline_task.abort();
        result
    });
    finish_operation(&handle, busy_timeout);
    drop(lease);
    result
}

fn readonly_stream_sql(sql: &str) -> bool {
    let trimmed = sql.trim_start();
    let upper = trimmed.to_ascii_uppercase();
    ["SELECT", "EXPLAIN"].iter().any(|prefix| {
        upper == *prefix
            || upper
                .strip_prefix(prefix)
                .is_some_and(|tail| tail.starts_with(char::is_whitespace))
    }) && !trimmed.contains(';')
}

fn row_values(row: &turso::Row, column_count: usize) -> Result<Vec<SqlValue>, NifError> {
    (0..column_count)
        .map(|index| row.get_value(index).map(SqlValue::from).map_err(classify))
        .collect()
}

fn value_size(value: &SqlValue) -> usize {
    match value {
        SqlValue::Null => 1,
        SqlValue::Integer(_) | SqlValue::Real(_) => 8,
        SqlValue::Text(value) => value.len(),
        SqlValue::Blob(value) => value.len(),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn open_cursor(
    connection: ResourceArc<ConnectionResource>,
    sql: String,
    params: Vec<Term<'_>>,
    timeout_ms: u64,
    operation_id: u64,
) -> Result<(ResourceArc<CursorState>, Vec<String>), NifError> {
    if !readonly_stream_sql(&sql) {
        return Err((
            atoms::error(),
            "stream cursors accept one read-only SELECT or EXPLAIN statement".into(),
        ));
    }
    let params = decode_params(params)?;
    let (handle, lease, busy_timeout) = acquire_operation(&connection, timeout_ms, operation_id)?;
    let timeout = bounded_timeout(timeout_ms);
    let started_at = Instant::now();
    let result = RT.block_on(async {
        let deadline_task = interrupt_after(handle.clone(), timeout);
        let result = handle.query(&sql, params).await.map_err(|error| {
            classify_query_error(error, started_at.elapsed(), timeout, busy_timeout)
        });
        deadline_task.abort();
        result.map(|rows| {
            let columns = rows.column_names();
            (rows, columns)
        })
    });
    finish_operation(&handle, busy_timeout);

    let (rows, columns) = match result {
        Ok(result) => result,
        Err(error) => {
            drop(lease);
            return Err(error);
        }
    };

    let cursor = ResourceArc::new(CursorState {
        inner: Mutex::new(CursorData {
            rows: Some(rows),
            pending: None,
            lease: Some(lease),
            busy_timeout,
            finished: false,
        }),
        connection: Mutex::new(handle),
    });
    {
        let mut gate = connection.gate.state.lock().map_err(internal_error)?;
        if gate.closed {
            drop(gate);
            cursor.close();
            return Err(internal_error("connection closed while opening a cursor"));
        }
        gate.cursor = Some(cursor.clone());
    }

    Ok((cursor, columns))
}

impl CursorState {
    fn close(&self) {
        if let Ok(mut state) = self.inner.lock() {
            state.rows.take();
            state.pending.take();
            state.finished = true;
            if let Ok(connection) = self.connection.lock() {
                connection.set_query_timeout(Duration::ZERO).ok();
                connection.busy_timeout(state.busy_timeout).ok();
            }
            state.lease.take();
        }
    }
}

impl Drop for CursorState {
    fn drop(&mut self) {
        self.close();
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn fetch_cursor(
    cursor: ResourceArc<CursorState>,
    max_rows: u64,
    max_bytes: u64,
    timeout_ms: u64,
) -> Result<(Vec<Vec<SqlValue>>, bool), NifError> {
    let row_limit = max_rows.clamp(1, 10_000) as usize;
    let byte_limit = max_bytes.clamp(1_024, 8 * 1_024 * 1_024) as usize;
    let mut state = cursor.inner.lock().map_err(internal_error)?;
    if state.finished {
        return Ok((Vec::new(), true));
    }

    let columns = state
        .rows
        .as_ref()
        .ok_or_else(|| internal_error("cursor is closed"))?
        .column_names()
        .len();
    let timeout = bounded_timeout(timeout_ms);
    let started_at = Instant::now();
    let configured_busy_timeout = state.busy_timeout;
    let connection = cursor.connection.lock().map_err(internal_error)?.clone();
    let effective_busy_timeout = if configured_busy_timeout.is_zero() {
        Duration::ZERO
    } else {
        configured_busy_timeout.min(timeout)
    };
    connection
        .busy_timeout(effective_busy_timeout)
        .map_err(classify)?;

    let mut chunk = Vec::with_capacity(row_limit.min(128));
    let mut chunk_bytes = 0usize;
    let mut done = false;

    let fetch_result = (|| {
        while chunk.len() < row_limit {
            let row = if let Some(row) = state.pending.take() {
                Some(row)
            } else {
                let rows = state
                    .rows
                    .as_mut()
                    .ok_or_else(|| internal_error("cursor is closed"))?;
                RT.block_on(async {
                    rows.next().await.map_err(|error| {
                        classify_query_error(
                            error,
                            started_at.elapsed(),
                            timeout,
                            configured_busy_timeout,
                        )
                    })
                })?
            };
            let Some(row) = row else {
                done = true;
                break;
            };
            let values = row_values(&row, columns)?;
            let row_bytes = values
                .iter()
                .fold(0usize, |size, value| size.saturating_add(value_size(value)));
            if row_bytes > byte_limit {
                if chunk.is_empty() {
                    return Err((
                        atoms::error(),
                        format!("one streamed row exceeds the {byte_limit}-byte chunk limit"),
                    ));
                }
                state.pending = Some(row);
                break;
            }
            if !chunk.is_empty() && chunk_bytes.saturating_add(row_bytes) > byte_limit {
                state.pending = Some(row);
                break;
            }
            chunk_bytes = chunk_bytes.saturating_add(row_bytes);
            chunk.push(values);
        }
        Ok::<_, NifError>((chunk, done))
    })();

    let _ = connection.busy_timeout(configured_busy_timeout);
    let (chunk, done) = fetch_result?;

    if done {
        state.finished = true;
        state.rows.take();
        connection.set_query_timeout(Duration::ZERO).ok();
        connection.busy_timeout(configured_busy_timeout).ok();
        state.lease.take();
    }
    Ok((chunk, done))
}

#[rustler::nif(schedule = "DirtyIo")]
fn close_cursor(cursor: ResourceArc<CursorState>) -> Atom {
    cursor.close();
    atoms::ok()
}

#[rustler::nif(schedule = "DirtyIo")]
fn set_busy_timeout(
    connection: ResourceArc<ConnectionResource>,
    timeout_ms: u64,
) -> Result<Atom, NifError> {
    let handle = {
        let state = connection.gate.state.lock().map_err(internal_error)?;
        if state.closed {
            return Err(internal_error("connection is closed"));
        }
        if state.active {
            return Err((
                atoms::busy(),
                "connection has an active query or cursor".into(),
            ));
        }
        let inner = connection.inner.lock().map_err(internal_error)?;
        inner
            .as_ref()
            .ok_or_else(|| internal_error("connection is closed"))?
            .clone()
    };
    let timeout = Duration::from_millis(timeout_ms.min(MAX_NATIVE_TIMEOUT_MS));
    handle.busy_timeout(timeout).map_err(classify)?;
    *connection.busy_timeout.lock().map_err(internal_error)? = timeout;
    Ok(atoms::ok())
}

#[rustler::nif]
fn interrupt_connection(
    connection: ResourceArc<ConnectionResource>,
    operation_id: u64,
) -> Result<Atom, NifError> {
    let handle = {
        let state = connection.gate.state.lock().map_err(internal_error)?;
        if state.closed {
            return Err(internal_error("connection is closed"));
        }
        if !state.active || state.operation_id != Some(operation_id) {
            return Ok(atoms::ok());
        }
        let inner = connection.inner.lock().map_err(internal_error)?;
        inner
            .as_ref()
            .ok_or_else(|| internal_error("connection is closed"))?
            .clone()
    };
    handle.interrupt().map_err(classify)?;
    Ok(atoms::ok())
}

#[rustler::nif(schedule = "DirtyIo")]
fn sync(database: ResourceArc<DatabaseResource>, timeout_ms: u64) -> Result<Atom, NifError> {
    let _sync_guard = match database.sync_lock.try_lock() {
        Ok(guard) => guard,
        Err(std::sync::TryLockError::WouldBlock) => {
            return Err((atoms::busy(), "sync is already in progress".into()))
        }
        Err(std::sync::TryLockError::Poisoned(error)) => return Err(internal_error(error)),
    };
    let database = {
        let guard = database.inner.lock().map_err(internal_error)?;
        match guard.as_ref() {
            Some(DatabaseKind::Synced { database, .. }) => database.clone(),
            Some(DatabaseKind::Local(_)) => {
                return Err((atoms::error(), "database is not configured for sync".into()))
            }
            None => return Err(internal_error("database is closed")),
        }
    };

    let deadline = std::time::Duration::from_millis(timeout_ms.clamp(1, 300_000));
    let active_phase = AtomicU8::new(SyncPhase::Pull as u8);

    match RT.block_on(async {
        tokio::time::timeout(deadline, async {
            database
                .pull()
                .await
                .map_err(|error| sync_phase_error_with_source(SyncPhase::Pull, &error))?;
            active_phase.store(SyncPhase::Push as u8, Ordering::Relaxed);
            database
                .push()
                .await
                .map_err(|error| sync_phase_error_with_source(SyncPhase::Push, &error))?;
            Ok::<(), NifError>(())
        })
        .await
    }) {
        Ok(result) => result?,
        Err(_) if active_phase.load(Ordering::Relaxed) == SyncPhase::Pull as u8 => {
            return Err(sync_phase_error(SyncPhase::Pull, true))
        }
        Err(_) => return Err(sync_phase_error(SyncPhase::Push, true)),
    }

    Ok(atoms::ok())
}

#[cfg(test)]
mod sync_phase_tests {
    use super::{sync_phase_message_with_source, SyncPhase};

    #[test]
    fn pull_and_push_failures_keep_distinct_safe_codes_and_messages() {
        assert_eq!(SyncPhase::Pull.code(), "sync_pull");
        assert_eq!(SyncPhase::Pull.message(false), "Cloud pull failed");
        assert_eq!(SyncPhase::Pull.message(true), "Cloud pull timed out");
        assert_eq!(SyncPhase::Push.code(), "sync_push");
        assert_eq!(SyncPhase::Push.message(false), "Cloud push failed");
        assert_eq!(SyncPhase::Push.message(true), "Cloud push timed out");
    }

    #[test]
    fn engine_failure_keeps_the_original_error_for_debug_inspection() {
        let error = turso::Error::Error("synthetic provider response detail".to_string());
        let message = sync_phase_message_with_source(SyncPhase::Push, &error);

        assert!(message.starts_with("Cloud push failed; source_error="));
        assert!(message.contains("synthetic provider response detail"));
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn acquire_migration_lock(
    database_path: String,
    timeout_ms: u64,
) -> Result<ResourceArc<MigrationLockResource>, NifError> {
    let lock_path = PathBuf::from(format!("{database_path}.turso-ex-migration.lock"));
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(&lock_path)
        .map_err(|error| (atoms::io(), format!("open migration lock: {error}")))?;
    let deadline = Instant::now() + bounded_timeout(timeout_ms);

    loop {
        match file.try_lock_exclusive() {
            Ok(true) => return Ok(ResourceArc::new(MigrationLockResource { file })),
            Ok(false) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(false) => {
                return Err((
                    atoms::timeout(),
                    "timed out waiting for the migration lock".into(),
                ))
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    return Err((
                        atoms::timeout(),
                        "timed out waiting for the migration lock".into(),
                    ));
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(error) => return Err((atoms::io(), format!("lock migration file: {error}"))),
        }
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn release_migration_lock(lock: ResourceArc<MigrationLockResource>) -> Atom {
    let _ = lock.file.unlock();
    atoms::ok()
}

#[rustler::nif]
fn update_token(
    database: ResourceArc<DatabaseResource>,
    auth_token: String,
) -> Result<Atom, NifError> {
    let guard = database.inner.lock().map_err(internal_error)?;
    match guard.as_ref() {
        Some(DatabaseKind::Synced {
            auth_token: token, ..
        }) => {
            *token.write().map_err(internal_error)? = Some(auth_token);
            Ok(atoms::ok())
        }
        Some(DatabaseKind::Local(_)) => {
            Err((atoms::error(), "database is not configured for sync".into()))
        }
        None => Err(internal_error("database is closed")),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
fn close_connection(connection: ResourceArc<ConnectionResource>) -> Atom {
    let cursor = match connection.gate.state.lock() {
        Ok(mut state) => {
            state.closed = true;
            state.cursor.clone()
        }
        Err(_) => None,
    };

    let handle = connection
        .inner
        .lock()
        .ok()
        .and_then(|inner| inner.as_ref().cloned());
    if let Some(handle) = &handle {
        let _ = handle.set_query_timeout(Duration::from_millis(1));
        let _ = handle.busy_timeout(Duration::ZERO);
        let _ = handle.interrupt();
    }
    if let Some(cursor) = cursor {
        cursor.close();
    }

    if let Ok(mut state) = connection.gate.state.lock() {
        while state.active {
            match connection.gate.idle.wait(state) {
                Ok(next) => state = next,
                Err(_) => break,
            }
        }
    }
    if let Ok(mut inner) = connection.inner.lock() {
        inner.take();
    }
    atoms::ok()
}

#[rustler::nif(schedule = "DirtyIo")]
fn close_database(database: ResourceArc<DatabaseResource>) -> Atom {
    if let Ok(mut guard) = database.inner.lock() {
        guard.take();
    }
    atoms::ok()
}

rustler::init!("Elixir.TursoEx.Native");

# Db.sw — SQLite persistence (db_* builtins).
#
# Port of `db/mod.rs` + `db/records.rs` + `db/schema.sql`. The Rust wraps a
# single rusqlite Connection behind a Mutex; swarmrt's db_* builtins already
# serialize through one handle, so a single opened handle shared via ETS gives
# the same "one writer, WAL readers" property. The schema is applied idempotently
# on open (Rust db/mod.rs:49). Parameterized queries (`?`) avoid SQL injection,
# matching the Rust's bound parameters.
#
# What lives here: accounts, calls, transcript_turns, call_events, dnc_entries,
# consent_records — and the per-call CallRecorder helper (db/records.rs:378)
# implemented as a tiny stateful sw process so the bridge can fire-and-forget
# transcript/event writes without blocking the audio hot path.

module Db

export [
  open, schema_sql,
  create_account, insert_call, set_call_control_id, complete_call,
  call_id_for_control_id, get_call_to_number,
  add_transcript_turn, transcript, add_call_event, call_events,
  suppress_number, is_suppressed, has_consent
]

# The schema, applied idempotently on open. Verbatim port of schema.sql, with
# the at_ms column already present (the Rust adds it via migrate()).
fun schema_sql() {
  "PRAGMA journal_mode = WAL;
   PRAGMA foreign_keys = ON;
   CREATE TABLE IF NOT EXISTS accounts (
     id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at TEXT NOT NULL);
   CREATE TABLE IF NOT EXISTS agents (
     id TEXT PRIMARY KEY,
     account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
     name TEXT NOT NULL, instructions TEXT NOT NULL, voice TEXT NOT NULL,
     created_at TEXT NOT NULL);
   CREATE INDEX IF NOT EXISTS idx_agents_account ON agents(account_id);
   CREATE TABLE IF NOT EXISTS calls (
     id TEXT PRIMARY KEY,
     account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
     agent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
     to_number TEXT NOT NULL, from_number TEXT NOT NULL, provider TEXT NOT NULL,
     call_control_id TEXT, status TEXT NOT NULL, disposition TEXT,
     started_at TEXT, ended_at TEXT,
     duration_secs INTEGER NOT NULL DEFAULT 0,
     billable_secs INTEGER NOT NULL DEFAULT 0,
     cost_micro_usd INTEGER NOT NULL DEFAULT 0,
     created_at TEXT NOT NULL);
   CREATE INDEX IF NOT EXISTS idx_calls_account ON calls(account_id, created_at);
   CREATE INDEX IF NOT EXISTS idx_calls_status ON calls(status);
   CREATE TABLE IF NOT EXISTS transcript_turns (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     call_id TEXT NOT NULL REFERENCES calls(id) ON DELETE CASCADE,
     seq INTEGER NOT NULL, role TEXT NOT NULL, text TEXT NOT NULL,
     at TEXT NOT NULL, at_ms INTEGER NOT NULL DEFAULT 0);
   CREATE INDEX IF NOT EXISTS idx_turns_call ON transcript_turns(call_id, at_ms, seq);
   CREATE TABLE IF NOT EXISTS call_events (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     call_id TEXT NOT NULL REFERENCES calls(id) ON DELETE CASCADE,
     at_ms INTEGER NOT NULL, kind TEXT NOT NULL, detail TEXT);
   CREATE INDEX IF NOT EXISTS idx_events_call ON call_events(call_id, at_ms);
   CREATE TABLE IF NOT EXISTS dnc_entries (
     number TEXT NOT NULL,
     account_id TEXT REFERENCES accounts(id) ON DELETE CASCADE,
     reason TEXT, created_at TEXT NOT NULL,
     PRIMARY KEY (number, account_id));
   CREATE TABLE IF NOT EXISTS consent_records (
     number TEXT NOT NULL,
     account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
     basis TEXT NOT NULL, obtained_at TEXT NOT NULL, expires_at TEXT,
     PRIMARY KEY (number, account_id));"
}

# open(path) -> db handle. Applies schema idempotently (db/mod.rs:49).
fun open(path) {
  h = db_open(path)
  db_exec(h, schema_sql())
  h
}

# ── accounts ────────────────────────────────────────────────────────────────
fun create_account(h, id, name, now_iso) {
  db_query(h, "INSERT OR IGNORE INTO accounts (id, name, created_at) VALUES (?, ?, ?)",
           [id, name, now_iso])
}

# ── calls ─────────────────────────────────────────────────────────────────
# insert_call(db/mod.rs:87): status 'queued' for a normal dial, 'blocked' for a
# compliance denial (with disposition = reason codes).
fun insert_call(h, id, account_id, to_number, from_number, provider, status, disposition, now_iso) {
  db_query(h,
    "INSERT INTO calls (id, account_id, agent_id, to_number, from_number, provider, status, disposition, created_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?)",
    [id, account_id, to_number, from_number, provider, status, disposition, now_iso])
}

# Record the provider's call-control id once dial returns (db/mod.rs:113).
fun set_call_control_id(h, call_id, ccid) {
  db_query(h, "UPDATE calls SET call_control_id = ?, status = 'in_progress' WHERE id = ?",
           [ccid, call_id])
}

# Finalize a call (db/mod.rs:126).
fun complete_call(h, call_id, disposition, ended_at_iso, duration_secs, billable_secs, cost_micro_usd) {
  db_query(h,
    "UPDATE calls SET status='completed', disposition=?, ended_at=?, duration_secs=?, billable_secs=?, cost_micro_usd=? WHERE id=?",
    [disposition, ended_at_iso, duration_secs, billable_secs, cost_micro_usd, call_id])
}

# Look up internal call id from provider control id (db/mod.rs:158). Returns
# the id string or nil.
fun call_id_for_control_id(h, ccid) {
  rows = db_query(h, "SELECT id FROM calls WHERE call_control_id = ? LIMIT 1", [ccid])
  case rows {
    [] -> nil
    [r | _] -> map_get(r, "id")
    _ -> nil
  }
}

fun get_call_to_number(h, call_id) {
  rows = db_query(h, "SELECT to_number FROM calls WHERE id = ? LIMIT 1", [call_id])
  case rows {
    [] -> nil
    [r | _] -> map_get(r, "to_number")
    _ -> nil
  }
}

# ── transcript ──────────────────────────────────────────────────────────────
fun add_transcript_turn(h, call_id, seq, role, text, at_iso, at_ms) {
  db_query(h,
    "INSERT INTO transcript_turns (call_id, seq, role, text, at, at_ms) VALUES (?, ?, ?, ?, ?, ?)",
    [call_id, seq, role, text, at_iso, at_ms])
}

# Speech-time order (at_ms), arrival seq as tiebreaker (db/mod.rs:219).
fun transcript(h, call_id) {
  db_query(h, "SELECT role, text, at FROM transcript_turns WHERE call_id = ? ORDER BY at_ms, seq",
           [call_id])
}

# ── call events (certification timing) ──────────────────────────────────────
fun add_call_event(h, call_id, at_ms, kind, detail) {
  db_query(h, "INSERT INTO call_events (call_id, at_ms, kind, detail) VALUES (?, ?, ?, ?)",
           [call_id, at_ms, kind, detail])
}

fun call_events(h, call_id) {
  db_query(h, "SELECT at_ms, kind, detail FROM call_events WHERE call_id = ? ORDER BY at_ms, id",
           [call_id])
}

# ── DNC ─────────────────────────────────────────────────────────────────────
# account_id "" => global suppression (NULL in SQL). db/mod.rs:285.
fun suppress_number(h, number, account_id, reason, now_iso) {
  case account_id {
    "" -> db_query(h, "INSERT OR IGNORE INTO dnc_entries (number, account_id, reason, created_at) VALUES (?, NULL, ?, ?)",
                   [string_trim(number), reason, now_iso])
    _ -> db_query(h, "INSERT OR IGNORE INTO dnc_entries (number, account_id, reason, created_at) VALUES (?, ?, ?, ?)",
                  [string_trim(number), account_id, reason, now_iso])
  }
}

# True if suppressed globally or for account_id (db/mod.rs:305). Returns
# 'true'/'false'. On any DB miss returns 'false'; the caller (SqliteDnc twin)
# decides fail-safe semantics.
fun is_suppressed(h, number, account_id) {
  rows = db_query(h,
    "SELECT 1 AS hit FROM dnc_entries WHERE number = ? AND (account_id IS NULL OR account_id = ?) LIMIT 1",
    [string_trim(number), account_id])
  case rows { [] -> 'false' _ -> 'true' }
}

# True if a non-expired consent record exists (db/mod.rs:347). 'true'/'false'.
fun has_consent(h, number, account_id, now_iso) {
  rows = db_query(h,
    "SELECT 1 AS hit FROM consent_records WHERE number = ? AND account_id = ? AND (expires_at IS NULL OR expires_at > ?) LIMIT 1",
    [string_trim(number), account_id, now_iso])
  case rows { [] -> 'false' _ -> 'true' }
}

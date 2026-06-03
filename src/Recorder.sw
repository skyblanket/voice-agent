# Recorder.sw — per-call persistence helper (port of db/records.rs CallRecorder).
#
# The Rust CallRecorder is an Arc-shared struct with interior mutability (Mutex /
# AtomicI64) holding the resolved call id, the callee number, a monotonic
# transcript seq, the call-start instant, and the last caller end-of-speech ms.
# The bridge calls record_event / record_turn / finalize / suppress on it from
# the hot loop.
#
# In sw the idiomatic shape is a tiny STATEFUL PROCESS: the bridge sends it
# fire-and-forget messages (resolve / event / turn / finalize / opt_out) so DB
# writes never block the audio path, and the per-call mutable state lives in the
# recursion arg instead of a Mutex. It "no-ops gracefully" until resolve() finds
# a call row (records.rs:376) — events/turns sent before resolution are dropped,
# exactly like the Rust.

module Recorder

import Db

export [start, resolve, event, turn, finalize, opt_out]

# start(db, account_id, started_ms) -> recorder pid.
fun start(db, account_id, started_ms) {
  spawn(loop(init_state(db, account_id, started_ms)))
}

fun init_state(db, account_id, started_ms) {
  s = map_new()
  s = map_put(s, "db", db)
  s = map_put(s, "account_id", account_id)
  s = map_put(s, "started_ms", started_ms)
  s = map_put(s, "call_id", "")          # "" until resolved
  s = map_put(s, "to_number", "")
  s = map_put(s, "seq", 0)
  map_put(s, "last_caller_ms", 0 - 1)    # -1 = unset
}

# ── client API (async sends; never block the bridge) ─────────────────────────
fun resolve(rec, control_id) { send(rec, {'resolve', control_id}) }
fun event(rec, kind, detail) { send(rec, {'event', kind, detail}) }
fun turn(rec, role, text) { send(rec, {'turn', role, text}) }
fun finalize(rec, disposition, duration_secs) { send(rec, {'finalize', disposition, duration_secs}) }
fun opt_out(rec) { send(rec, {'opt_out'}) }

# ── the recorder process loop ────────────────────────────────────────────────
fun loop(st) {
  receive {
    {'resolve', control_id} ->
      loop(do_resolve(st, control_id))
    {'event', kind, detail} ->
      loop(do_event(st, kind, detail))
    {'turn', role, text} ->
      loop(do_turn(st, role, text))
    {'finalize', disposition, dur} ->
      do_finalize(st, disposition, dur)
      loop(st)
    {'opt_out'} ->
      do_opt_out(st)
      loop(st)
    'stop' -> 'ok'
    _other -> loop(st)
  }
}

fun now_ms(st) { timestamp() - map_get(st, "started_ms") }

# Resolve + cache the internal call id from the provider's control id
# (records.rs:411). Also caches the callee number for opt-out suppression.
fun do_resolve(st, control_id) {
  db = map_get(st, "db")
  id = Db.call_id_for_control_id(db, control_id)
  case id {
    nil -> st  # no pre-inserted row — nothing to record against
    "" -> st
    _ ->
      to_num = Db.get_call_to_number(db, id)
      st2 = map_put(st, "call_id", id)
      map_put(st2, "to_number", case to_num { nil -> "" _ -> to_num })
  }
}

# Record a timestamped cert event; no-op until resolved (records.rs:431). Tracks
# the caller's last end-of-speech unconditionally for speech-time ordering.
fun do_event(st, kind, detail) {
  at = now_ms(st)
  st2 = case kind {
    "speech_stopped" -> map_put(st, "last_caller_ms", at)
    _ -> st
  }
  cid = map_get(st2, "call_id")
  case cid {
    "" -> st2
    _ ->
      d = case detail { "" -> nil _ -> detail }
      Db.add_call_event(map_get(st2, "db"), cid, at, kind, d)
      st2
  }
}

# Append a transcript turn; no-op until resolved (records.rs:450). Caller turns
# are stamped at their SPEECH time (last_caller_ms) so a late-arriving caller
# transcript lands in true conversational order, not after the agent reply.
fun do_turn(st, role, text) {
  cid = map_get(st, "call_id")
  case cid {
    "" -> st
    _ ->
      seq = map_get(st, "seq")
      now_iso = iso_now()
      at_ms = case role {
        "caller" ->
          lc = map_get(st, "last_caller_ms")
          if (lc < 0) { now_ms(st) } else { lc }
        _ -> now_ms(st)
      }
      Db.add_transcript_turn(map_get(st, "db"), cid, seq, role, text, now_iso, at_ms)
      map_put(st, "seq", seq + 1)
  }
}

# Finalize: status/disposition/duration/metered cost (records.rs:473).
# Cost = duration * COST_MICRO_USD_PER_SEC (bridge.rs:53 placeholder = 2000).
fun do_finalize(st, disposition, dur_secs) {
  cid = map_get(st, "call_id")
  case cid {
    "" -> 'ok'
    _ ->
      cost = dur_secs * 2000
      Db.complete_call(map_get(st, "db"), cid, disposition, iso_now(), dur_secs, dur_secs, cost)
  }
}

# Suppress the cached callee on opt-out (records.rs:493). No-op if unresolved.
fun do_opt_out(st) {
  num = map_get(st, "to_number")
  case num {
    "" -> 'ok'
    _ ->
      acct = map_get(st, "account_id")
      Db.suppress_number(map_get(st, "db"), num, acct, "opt_out", iso_now())
      print(f"caller opted out — added to DNC: {num}")
  }
}

# ISO-8601-ish timestamp. swarmrt has no calendar builtin (the timezone GAP),
# so we record the epoch millisecond marker as the `at` string. It preserves
# strict ordering (which is all the transcript `at` column is used for); a
# human-readable RFC3339 needs the same calendar library the compliance gap
# describes. Documented in docs/RUNBOOK.md.
fun iso_now() { f"@{timestamp()}ms" }

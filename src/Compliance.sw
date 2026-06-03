# Compliance.sw — the pre-call gate. Every outbound call must pass evaluate()
# before it is dialed.
#
# Port of `compliance/mod.rs`. Three checks, in the universal order:
#   - DNC suppression   — never dial a number on the do-not-call list.
#   - Calling hours     — only within the callee's legal local window
#                         (US TCPA 8am-9pm; India TRAI 9am-9pm), enforced
#                         CONSERVATIVELY across every timezone the country spans.
#   - Consent           — a pluggable seam, gated behind require_consent (off by
#                         default for the warm/opt-in use case).
#
# Like the Rust, the check logic is PURE and time-injected: `evaluate_at(number,
# now_ms, ...)` takes the instant, so it is deterministically testable;
# `evaluate(...)` just supplies `timestamp()`. It collects ALL failing reasons
# rather than short-circuiting (compliance/mod.rs:257).
#
# ── swarmrt GAP (production voice) ──────────────────────────────────────────
# The Rust uses `chrono` (Utc::now().with_timezone(FixedOffset).hour()) for the
# calling-hours check. swarmrt has NO calendar/timezone builtins — only
# `timestamp()` (ms since the Unix epoch). For the calling-hours check that is
# actually SUFFICIENT and needs no calendar: hour-of-day in UTC is a pure
# function of the epoch second — `(epoch_secs / 3600) mod 24` — and a fixed
# UTC offset (in minutes) shifts it linearly. No leap-second / DST handling is
# required because the Rust deliberately ignores DST too (mod.rs:86, "DST
# ignored — erring toward the tighter window"). So we compute local hour
# entirely in sw from the millisecond clock with zero runtime change. The only
# thing a calendar WOULD buy us — DST-correct windows or per-area-code tz —
# the Rust also punts on, so we are at full parity. Documented in
# docs/RUNBOOK.md as the one place a real time library would matter.

module Compliance

export [
  country_from_e164, calling_window, tz_offsets_minutes,
  local_hour_for_offset, within_calling_hours,
  evaluate, evaluate_at, reasons_to_codes
]

# ── country classification (mod.rs:43) ──────────────────────────────────────
# +91<num> -> 'india', +1<num> -> 'us', else 'unknown'. The "+1"/"+91" alone
# (code only, no subscriber number) classifies as 'unknown' (test mod.rs:355).
fun country_from_e164(number) {
  n = string_trim(number)
  if (string_starts_with(n, "+91") && (string_length(n) > 3)) { 'india' }
  else { if (string_starts_with(n, "+1") && (string_length(n) > 2)) { 'us' }
  else { 'unknown' } }
}

# Legal local window [start_hour, end_hour) in 24h local time (mod.rs:61).
# Returns {start, end} or nil for unknown (no policy => deny known-regulated).
fun calling_window(country) {
  case country {
    'us' -> ({8, 21})      # TCPA 8am-9pm
    'india' -> ({9, 21})   # TRAI 9am-9pm
    _ -> nil
  }
}

# Representative UTC offsets (minutes) for the zones a country spans (mod.rs:83).
# The check requires the call to be inside the window in EVERY listed zone — a
# conservative stance. US spans Eastern(-300)..Pacific(-480); India is a single
# zone (+330). DST ignored on purpose.
fun tz_offsets_minutes(country) {
  case country {
    'us' -> [0 - 300, 0 - 360, 0 - 420, 0 - 480]
    'india' -> [330]
    _ -> []
  }
}

# Local hour (0..23) at a given UTC offset in minutes, from epoch milliseconds.
# Pure integer math — no calendar. mod.rs:325 local_hour_for_offset.
fun local_hour_for_offset(now_ms, offset_minutes) {
  total_minutes = (now_ms / 1000) / 60 + offset_minutes
  # floor-mod into [0, 1440) then take the hour. sw % can be negative for
  # negative operands, so normalize.
  m = total_minutes % 1440
  m2 = if (m < 0) { m + 1440 } else { m }
  m2 / 60
}

# Conservative calling-hours check: inside the window in EVERY zone (mod.rs:309).
# false (deny) if the country has no known zones.
fun within_calling_hours(country, window, now_ms) {
  offsets = tz_offsets_minutes(country)
  case offsets {
    [] -> 'false'
    _ -> all_in_window(offsets, window, now_ms)
  }
}

fun all_in_window(offsets, window, now_ms) {
  case offsets {
    [] -> 'true'
    [off | rest] ->
      h = local_hour_for_offset(now_ms, off)
      inside = (h >= elem(window, 0)) && (h < elem(window, 1))
      case inside {
        'true' -> all_in_window(rest, window, now_ms)
        _ -> 'false'
      }
  }
}

# ── evaluate ────────────────────────────────────────────────────────────────
# Returns {'allow'} or {'deny', [reason_atoms]}. Reasons are atoms:
#   'on_dnc_list' | 'outside_calling_hours' | 'no_consent' | 'unknown_country'
# Faithful to mod.rs:257 evaluate_at — collects ALL reasons.
#
# `is_suppressed` is 'true'/'false' (already looked up by the caller, who owns
# the DNC backend — InMemory or SQLite). `policy` is a map with keys
# require_consent / allow_unknown_country / bypass_calling_hours (all
# 'true'/'false') and has_consent ('true'/'false', precomputed).
fun evaluate(number, is_suppressed, policy) {
  evaluate_at(number, timestamp(), is_suppressed, policy)
}

fun evaluate_at(number, now_ms, is_suppressed, policy) {
  country = country_from_e164(number)
  r0 = []
  r1 = case is_suppressed { 'true' -> list_append(r0, 'on_dnc_list') _ -> r0 }
  r2 = case pflag(policy, "require_consent") {
         'true' -> case pflag(policy, "has_consent") {
                     'true' -> r1
                     _ -> list_append(r1, 'no_consent')
                   }
         _ -> r1
       }
  win = calling_window(country)
  r3 = case win {
         nil ->
           # Unknown country: no window policy to verify against.
           case pflag(policy, "allow_unknown_country") {
             'true' -> r2
             _ -> list_append(r2, 'unknown_country')
           }
         _ ->
           bypass = pflag(policy, "bypass_calling_hours")
           ok = case bypass { 'true' -> 'true' _ -> within_calling_hours(country, win, now_ms) }
           case ok {
             'true' -> r2
             _ -> list_append(r2, 'outside_calling_hours')
           }
       }
  case r3 {
    [] -> ({'allow'})
    _ -> ({'deny', r3})
  }
}

# policy flag default 'false'
fun pflag(policy, key) {
  v = map_get(policy, key)
  case v { 'true' -> 'true' _ -> 'false' }
}

# reason atoms -> comma-joined code string for disposition/HTTP (matches the
# Rust as_code() strings exactly, mod.rs:192).
fun reasons_to_codes(reasons) { codes_acc(reasons, "") }

fun codes_acc(reasons, acc) {
  case reasons {
    [] -> acc
    [r | rest] ->
      code = to_string(r)
      sep = if (acc == "") { "" } else { "," }
      codes_acc(rest, acc ++ sep ++ code)
  }
}

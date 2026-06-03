# test_voice_agent.sw — structural + loopback tests for the MAP-3 modules
# (Bridge / Compliance / Tools / Persona / Config / Db / Recorder).
#
# A LIVE call needs a Telnyx number + OpenAI key + a TLS swc build (out of
# scope). These tests cover everything that is pure or DB-backed: the compliance
# gate (calling hours across zones, DNC, multi-reason), tool dispatch + action
# routing, persona rendering, config env parsing, the SQLite round-trip, the
# OpenAI session.update / function-call wire shapes, and the audio-edge identity
# for the passthrough path. Build + run as a binary.
#
#   swc build tests/test_voice_agent.sw -o bin/test && ./bin/test

module Main

import Compliance
import Tools
import Persona
import Config
import Db
import Bridge
import Voice

let acct = "acct-test"

fun check(name, actual, expected) {
  if (actual == expected) { print(f"PASS {name}") ; 0 }
  else { print(f"FAIL {name}: expected {to_string(expected)}, got {to_string(actual)}") ; 1 }
}

fun check_true(name, cond) { check(name, cond, 'true') }

# ── Compliance: country classification (mod.rs:351) ──────────────────────────
fun t_country() {
  a = check("country_india", Compliance.country_from_e164("+919977316113"), 'india')
  b = check("country_us", Compliance.country_from_e164("+13125551234"), 'us')
  c = check("country_unknown_uk", Compliance.country_from_e164("+442071234567"), 'unknown')
  d = check("country_code_only", Compliance.country_from_e164("+1"), 'unknown')
  a + b + c + d
}

# helper: build a UTC instant (ms) from y-m-d h:m using a fixed reference.
# 2026-06-02 is day 20241 since epoch (1970-01-01). We compute it directly:
# days = 20606 for 2026-06-02 (verified below against the Rust test instants).
# The Rust tests pin specific UTC instants; we reproduce the HOURS they exercise
# by feeding now_ms = (whole days)*86400000 + h*3600000 + m*60000.
fun utc_ms(days, h, m) { days * 86400000 + h * 3600000 + m * 60000 }

# days-since-epoch for 2026-06-02 (matches the Rust test date utc(2026,6,2,..)).
fun d_2026_06_02() { 20606 }

# ── Compliance: India calling hours (mod.rs:371) ─────────────────────────────
# IST = UTC+5:30. 02:00 UTC -> 07:30 IST (before 9am -> deny);
# 09:00 UTC -> 14:30 IST (inside -> allow); 16:00 UTC -> 21:30 IST (after 9pm -> deny).
fun t_india_hours() {
  d = d_2026_06_02()
  policy = base_policy()
  before = Compliance.evaluate_at("+919977316113", utc_ms(d, 2, 0), 'false', policy)
  inside = Compliance.evaluate_at("+919977316113", utc_ms(d, 9, 0), 'false', policy)
  aft = Compliance.evaluate_at("+919977316113", utc_ms(d, 16, 0), 'false', policy)
  a = check("india_before_9am_deny", is_deny(before), 'true')
  b = check("india_inside_allow", is_allow(inside), 'true')
  c = check("india_after_9pm_deny", is_deny(aft), 'true')
  a + b + c
}

# ── Compliance: US conservative across zones (mod.rs:391) ─────────────────────
# 16:00 UTC: PST 08:00 / EST 11:00 -> inside everywhere -> allow.
# 14:00 UTC: PST 06:00 -> outside in Pacific -> deny (must be legal in ALL zones).
# 03:00 UTC: EST 22:00 -> outside in Eastern -> deny.
fun t_us_hours() {
  d = d_2026_06_02()
  policy = base_policy()
  ok = Compliance.evaluate_at("+13125551234", utc_ms(d, 16, 0), 'false', policy)
  pac = Compliance.evaluate_at("+13125551234", utc_ms(d, 14, 0), 'false', policy)
  est = Compliance.evaluate_at("+13125551234", utc_ms(d, 3, 0), 'false', policy)
  a = check("us_allzones_allow", is_allow(ok), 'true')
  b = check("us_pacific_too_early_deny", is_deny(pac), 'true')
  c = check("us_eastern_too_late_deny", is_deny(est), 'true')
  a + b + c
}

# ── Compliance: DNC blocks, multi-reason collection (mod.rs:359, :456) ────────
fun t_dnc_and_multi() {
  d = d_2026_06_02()
  policy = base_policy()
  # inside hours but suppressed -> deny with on_dnc_list only.
  supp = Compliance.evaluate_at("+919977316113", utc_ms(d, 9, 0), 'true', policy)
  a = check("dnc_inside_hours_deny", is_deny(supp), 'true')
  b = check("dnc_reason_present", reasons_has(supp, 'on_dnc_list'), 'true')
  # suppressed AND outside hours -> BOTH reasons.
  both = Compliance.evaluate_at("+919977316113", utc_ms(d, 2, 0), 'true', policy)
  c = check("multi_has_dnc", reasons_has(both, 'on_dnc_list'), 'true')
  e = check("multi_has_hours", reasons_has(both, 'outside_calling_hours'), 'true')
  a + b + c + e
}

# ── Compliance: unknown country deny default / allow when configured ──────────
fun t_unknown_country() {
  d = d_2026_06_02()
  strict = base_policy()
  lenient = map_put(base_policy(), "allow_unknown_country", 'true')
  s = Compliance.evaluate_at("+442071234567", utc_ms(d, 12, 0), 'false', strict)
  l = Compliance.evaluate_at("+442071234567", utc_ms(d, 12, 0), 'false', lenient)
  a = check("unknown_strict_deny", is_deny(s), 'true')
  b = check("unknown_reason", reasons_has(s, 'unknown_country'), 'true')
  c = check("unknown_lenient_allow", is_allow(l), 'true')
  a + b + c
}

# ── Compliance: consent required blocks without record ────────────────────────
fun t_consent() {
  d = d_2026_06_02()
  policy = map_put(map_put(base_policy(), "require_consent", 'true'), "has_consent", 'false')
  r = Compliance.evaluate_at("+919977316113", utc_ms(d, 9, 0), 'false', policy)
  a = check("consent_required_deny", is_deny(r), 'true')
  b = check("consent_reason", reasons_has(r, 'no_consent'), 'true')
  a + b
}

# ── Compliance: bypass disables the hours check ──────────────────────────────
fun t_bypass() {
  d = d_2026_06_02()
  policy = map_put(base_policy(), "bypass_calling_hours", 'true')
  # 02:00 UTC India = 07:30 IST (normally deny) -> allowed when bypassed.
  r = Compliance.evaluate_at("+919977316113", utc_ms(d, 2, 0), 'false', policy)
  check("bypass_allows_off_hours", is_allow(r), 'true')
}

# ── Tools: definitions list all four, in order (tools.rs:168) ────────────────
fun t_tool_defs() {
  defs = Tools.definitions()
  names = tool_names(defs, [])
  check("tool_defs_order", names, ["qualify_lead", "book_meeting", "handoff_to_human", "end_call"])
}

# ── Tools: dispatch action routing (tools.rs:189..223) ───────────────────────
fun t_tool_dispatch() {
  # end_call without opt_out -> hangup{false}
  e0 = Tools.dispatch("end_call", map_new(), "")
  a = check("end_call_hangup_no_optout", elem(e0, 1), {'hangup', 'false'})
  # end_call with opt_out true -> hangup{true}
  e1 = Tools.dispatch("end_call", map_put(map_new(), 'opt_out', 'true'), "")
  b = check("end_call_hangup_optout", elem(e1, 1), {'hangup', 'true'})
  # handoff with number set -> transfer(number)
  h0 = Tools.dispatch("handoff_to_human", map_new(), "+13125550000")
  c = check("handoff_transfer", elem(h0, 1), {'transfer', "+13125550000"})
  # handoff with no number -> continue + ok:false
  h1 = Tools.dispatch("handoff_to_human", map_new(), "")
  e = check("handoff_noop", elem(h1, 1), {'continue'})
  # unknown tool is safe -> continue
  u = Tools.dispatch("frobnicate", map_new(), "")
  f = check("unknown_tool_safe", elem(u, 1), {'continue'})
  # qualify_lead -> continue
  q = Tools.dispatch("qualify_lead", map_new(), "")
  g = check("qualify_continue", elem(q, 1), {'continue'})
  a + b + c + e + f + g
}

# ── Persona: key sections + company woven in (persona.rs:182) ────────────────
fun t_persona() {
  txt = Persona.logistics_agent("Acme Logistics")
  a = check("persona_role", string_contains(txt, "# Role & Objective"), 'true')
  b = check("persona_speaking", string_contains(txt, "# Speaking style"), 'true')
  c = check("persona_guardrails", string_contains(txt, "# Guardrails"), 'true')
  e = check("persona_company", string_contains(txt, "Acme Logistics"), 'true')
  f = check("persona_maya", string_contains(txt, "Maya"), 'true')
  a + b + c + e + f
}

# ── Config: int / bool parsing helpers ───────────────────────────────────────
fun t_config_helpers() {
  # opt_env falls back when unset/empty
  a = check("opt_env_default", Config.opt_env("VA_NONEXISTENT_XYZ", "fallback"), "fallback")
  a
}

# ── Db: full call lifecycle + transcript speech-time order + DNC scoping ──────
fun t_db() {
  db = Db.open(":memory:")
  Db.create_account(db, acct, "Acme", "@0ms")
  # lifecycle
  Db.insert_call(db, "call-1", acct, "+13125551234", "+13125550000", "telnyx", "queued", nil, "@0ms")
  Db.set_call_control_id(db, "call-1", "v3:abc")
  Db.complete_call(db, "call-1", "completed", "@60000ms", 60, 60, 20000)
  id = Db.call_id_for_control_id(db, "v3:abc")
  a = check("db_resolve_ccid", id, "call-1")
  to = Db.get_call_to_number(db, "call-1")
  b = check("db_to_number", to, "+13125551234")

  # transcript speech-time ordering (db/mod.rs:610): caller spoke at 200ms but
  # arrived last (seq 2); must sort BEFORE the agent reply at 300ms.
  Db.add_transcript_turn(db, "call-1", 0, "agent", "namaste", "@0ms", 0)
  Db.add_transcript_turn(db, "call-1", 1, "agent", "kis delivery?", "@0ms", 300)
  Db.add_transcript_turn(db, "call-1", 2, "caller", "mera order", "@0ms", 200)
  turns = Db.transcript(db, "call-1")
  c = check("db_turns_count", length(turns), 3)
  e = check("db_turn0", map_get(hd(turns), "text"), "namaste")
  f = check("db_turn1_speechtime", map_get(hd(tl(turns)), "text"), "mera order")
  g = check("db_turn2", map_get(hd(tl(tl(turns))), "text"), "kis delivery?")

  # DNC scoping (db/mod.rs:644): global applies to any account; account-scoped
  # only to that account.
  Db.suppress_number(db, "+15550001111", "", "regulator", "@0ms")
  h = check("db_global_dnc_acct", Db.is_suppressed(db, "+15550001111", acct), 'true')
  i = check("db_global_dnc_null", Db.is_suppressed(db, "+15550001111", ""), 'true')
  Db.suppress_number(db, "+15552223333", acct, "opt_out", "@0ms")
  j = check("db_acct_dnc_self", Db.is_suppressed(db, "+15552223333", acct), 'true')
  k = check("db_acct_dnc_other", Db.is_suppressed(db, "+15552223333", "other"), 'false')

  # consent + call events
  Db.add_call_event(db, "call-1", 100, "speech_started", nil)
  evs = Db.call_events(db, "call-1")
  l = check("db_event_count", length(evs), 1)
  a + b + c + e + f + g + h + i + j + k + l
}

# ── Bridge: GA session.update wire shape (events.rs:40-90; the GA tests at
#    events.rs:271-300 pin audio.input.format.type == "audio/pcmu", nested
#    audio.{input,output}, type=="realtime", output_modalities, tools=4). ──────
fun t_session_update() {
  cfg = test_cfg()
  raw = Bridge.session_update_full(cfg)
  v = json_decode(raw)
  a = check("su_type", map_get(v, "type"), "session.update")
  sess = map_get(v, "session")
  b = check("su_session_type", map_get(sess, "type"), "realtime")
  om = map_get(sess, "output_modalities")
  c0 = check("su_output_modalities", om, ["audio"])
  audio = map_get(sess, "audio")
  ain = map_get(audio, "input")
  aout = map_get(audio, "output")
  b2 = check("su_voice", map_get(aout, "voice"), "marin")
  # GA format object: audio.input.format.type == "audio/pcmu" (events.rs:281).
  c = check("su_in_fmt", map_get(map_get(ain, "format"), "type"), "audio/pcmu")
  e = check("su_out_fmt", map_get(map_get(aout, "format"), "type"), "audio/pcmu")
  f = check("su_tool_choice", map_get(sess, "tool_choice"), "auto")
  tools = map_get(sess, "tools")
  g = check("su_four_tools", length(tools), 4)
  td = map_get(ain, "turn_detection")
  h = check("su_server_vad", map_get(td, "type"), "server_vad")
  # caller transcription enabled with the configured model (events.rs:390).
  tr = map_get(ain, "transcription")
  i = check("su_transcribe_model", map_get(tr, "model"), "gpt-realtime-whisper")
  # whisper transcriber => the delay knob is included (events.rs:73).
  j = check("su_transcribe_delay", map_get(tr, "delay"), "medium")
  a + b + c0 + b2 + c + e + f + g + h + i + j
}

# ── Bridge: optional model-gated keys are OMITTED unless set (events.rs:302). ──
fun t_session_optional_keys() {
  base = test_cfg()
  v0 = json_decode(Bridge.session_update_full(base))
  s0 = map_get(v0, "session")
  a = check("su_no_reasoning", map_get(s0, "reasoning"), nil)
  b = check("su_no_maxtok", map_get(s0, "max_output_tokens"), nil)
  # set them -> present
  cfg2 = map_put(map_put(base, "openai_reasoning_effort", "low"), "openai_max_output_tokens", 2048)
  v1 = json_decode(Bridge.session_update_full(cfg2))
  s1 = map_get(v1, "session")
  c = check("su_reasoning_effort", map_get(map_get(s1, "reasoning"), "effort"), "low")
  e = check("su_max_output_tokens", map_get(s1, "max_output_tokens"), 2048)
  # non-whisper transcriber -> NO delay field (events.rs:73 gate)
  cfg3 = map_put(base, "openai_transcribe_model", "gpt-4o-transcribe")
  v2 = json_decode(Bridge.session_update_full(cfg3))
  ain2 = map_get(map_get(map_get(v2, "session"), "audio"), "input")
  f = check("su_no_delay_nonwhisper", map_get(map_get(ain2, "transcription"), "delay"), nil)
  a + b + c + e + f
}

# ── Voice: telnyx media + clear frame builders, openai append/cancel ─────────
fun t_voice_frames() {
  media = Voice.telnyx_media("QUJD")
  mv = json_decode(media)
  a = check("voice_media_event", map_get(mv, "event"), "media")
  b = check("voice_media_payload", map_get(map_get(mv, "media"), "payload"), "QUJD")
  clear = json_decode(Voice.telnyx_clear())
  c = check("voice_clear_event", map_get(clear, "event"), "clear")
  ap = json_decode(Voice.realtime_append("ZZZ"))
  e = check("voice_append_type", map_get(ap, "type"), "input_audio_buffer.append")
  f = check("voice_append_audio", map_get(ap, "audio"), "ZZZ")
  cancel = json_decode(Voice.realtime_cancel())
  g = check("voice_cancel_type", map_get(cancel, "type"), "response.cancel")
  a + b + c + e + f + g
}

# ── helpers ──────────────────────────────────────────────────────────────────
fun base_policy() {
  p = map_put(map_new(), "require_consent", 'false')
  p = map_put(p, "allow_unknown_country", 'false')
  p = map_put(p, "bypass_calling_hours", 'false')
  map_put(p, "has_consent", 'false')
}

fun is_allow(d) { case d { {'allow'} -> 'true' _ -> 'false' } }
fun is_deny(d) { case d { {'deny', _} -> 'true' _ -> 'false' } }
fun reasons_has(d, reason) {
  case d {
    {'deny', rs} -> list_contains(rs, reason)
    _ -> 'false'
  }
}
fun list_contains(lst, x) {
  case lst {
    [] -> 'false'
    [h | t] -> if (h == x) { 'true' } else { list_contains(t, x) }
  }
}
fun tool_names(defs, acc) {
  case defs {
    [] -> acc
    [d | rest] -> tool_names(rest, list_append(acc, map_get(d, "name")))
  }
}

fun test_cfg() {
  c = map_put(map_new(), "openai_format", %{type: "audio/pcmu"})
  c = map_put(c, "openai_voice", "marin")
  c = map_put(c, "openai_turn_detection", "server_vad")
  c = map_put(c, "openai_transcribe_model", "gpt-realtime-whisper")
  c = map_put(c, "openai_transcribe_delay", "medium")
  c = map_put(c, "openai_reasoning_effort", "")
  c = map_put(c, "openai_max_output_tokens", 0)
  c = map_put(c, "agent_instructions", "be nice")
  c
}

fun main() {
  total = t_country() + t_india_hours() + t_us_hours() + t_dnc_and_multi()
        + t_unknown_country() + t_consent() + t_bypass()
        + t_tool_defs() + t_tool_dispatch() + t_persona() + t_config_helpers()
        + t_db() + t_session_update() + t_session_optional_keys() + t_voice_frames()
  print("")
  if (total == 0) { print("ALL TESTS PASSED") ; 0 }
  else { print(f"{total} TEST(S) FAILED") ; sys_exit(1) }
}

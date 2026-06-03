# Config.sw — runtime configuration, loaded once from the environment.
#
# Port of the Rust `config.rs`. Rust builds an immutable `Config` struct shared
# behind an `Arc`; in sw the natural analogue is a single immutable map built
# once at startup and threaded into the per-call processes (or read from an ETS
# table). Required vars fail fast; optional vars fall back to documented
# defaults. The grouping mirrors the Rust (`openai`, `telnyx`, `audio`, `agent`,
# `call`) but is flattened into one map with dotted-ish keys for cheap lookup.
#
# Rust `Config::from_env` (config.rs:133) -> `Config.load()` here.

module Config

import Persona

export [load, get, geti, opt_env, req_env]

# ── env helpers ──────────────────────────────────────────────────────────
# Rust `optional_var` (config.rs:208): empty/whitespace-only is treated as
# absent. sw getenv returns nil when unset; we also treat "" as nil.
fun opt_env(key, default) {
  v = getenv(key)
  case v {
    nil -> default
    "" -> default
    _ -> v
  }
}

# Rust `required_var` (config.rs:201): missing required var aborts boot.
fun req_env(key) {
  v = getenv(key)
  case v {
    nil -> panic(f"missing required env var: {key}")
    "" -> panic(f"missing required env var: {key}")
    _ -> v
  }
}

# string env -> int (Rust `parse_var`, config.rs:214).
fun env_int(key, default) {
  v = getenv(key)
  case v {
    nil -> default
    "" -> default
    _ -> to_int(v)
  }
}

# truthy env: "true" or "1" (matches app.rs:67 COMPLIANCE_BYPASS_CALLING_HOURS).
fun env_bool(key) {
  v = opt_env(key, "false")
  (v == "true") || (v == "1")
}

# ── load ─────────────────────────────────────────────────────────────────
# Returns one flat config map. Done once at startup. The audio wire format
# gates the whole hot path: "pcmu" = passthrough (default), "pcm16" = transcode.
fun load() {
  company = opt_env("AGENT_COMPANY", "our company")

  # AGENT_INSTRUCTIONS overrides the built-in logistics persona (config.rs:187).
  instr = opt_env("AGENT_INSTRUCTIONS", Persona.logistics_agent(company))

  wire = opt_env("AUDIO_WIRE_FORMAT", "pcmu")
  # Validate (Rust config.rs:139 rejects anything but pcmu/pcm16).
  case wire {
    "pcmu" -> 'ok'
    "pcm16" -> 'ok'
    _ -> panic(f"AUDIO_WIRE_FORMAT must be 'pcmu' or 'pcm16', got '{wire}'")
  }

  # OpenAI Realtime audio `format` OBJECT handed to session.update.
  # GA contract (events.rs:48 + audio/mod.rs:34 WireFormat::openai_format):
  #   pcmu  -> {"type":"audio/pcmu"}                 (µ-law passthrough)
  #   pcm16 -> {"type":"audio/pcm","rate":24000}     (linear PCM 24kHz)
  # This is the OBJECT shape the GA `gpt-realtime` session expects, NOT the old
  # beta-flat "g711_ulaw" string. The model emits audio as
  # response.output_audio.delta to match (Bridge handle_openai).
  oa_format = if (wire == "pcmu") {
    %{type: "audio/pcmu"}
  } else {
    %{type: "audio/pcm", rate: 24000}
  }

  c = map_new()
  # server
  c = map_put(c, "bind_port", env_int("BIND_PORT", 8080))
  c = map_put(c, "api_auth_token", opt_env("API_AUTH_TOKEN", ""))
  c = map_put(c, "db_path", opt_env("DB_PATH", "voice-agent.db"))
  # openai
  c = map_put(c, "openai_api_key", req_env("OPENAI_API_KEY"))
  c = map_put(c, "openai_url", opt_env("OPENAI_REALTIME_URL", "wss://api.openai.com/v1/realtime"))
  # Defaults track config.rs exactly: gpt-realtime-mini (cheapest/fastest),
  # gpt-realtime-whisper transcriber, semantic_vad turn detection.
  c = map_put(c, "openai_model", opt_env("OPENAI_REALTIME_MODEL", "gpt-realtime-mini"))
  c = map_put(c, "openai_voice", opt_env("OPENAI_VOICE", "marin"))
  c = map_put(c, "openai_transcribe_model", opt_env("OPENAI_TRANSCRIBE_MODEL", "gpt-realtime-whisper"))
  # delay knob is ONLY valid for gpt-realtime-whisper (events.rs:73); default
  # "medium". Gated on the model name at session-build time.
  c = map_put(c, "openai_transcribe_delay", opt_env("OPENAI_TRANSCRIBE_DELAY", "medium"))
  c = map_put(c, "openai_turn_detection", opt_env("OPENAI_TURN_DETECTION", "semantic_vad"))
  # GA header (realtime.rs:15): openai-safety-identifier. "" => header omitted.
  c = map_put(c, "openai_safety_identifier", opt_env("OPENAI_SAFETY_IDENTIFIER", ""))
  # Optional, model-gated session keys (events.rs:81-87). "" / 0 => omitted.
  c = map_put(c, "openai_reasoning_effort", opt_env("OPENAI_REASONING_EFFORT", ""))
  c = map_put(c, "openai_max_output_tokens", env_int("OPENAI_MAX_OUTPUT_TOKENS", 0))
  c = map_put(c, "openai_reconnect_max", env_int("OPENAI_RECONNECT_MAX_ATTEMPTS", 3))
  # telnyx (the dial path; all required when actually placing calls)
  c = map_put(c, "telnyx_api_key", opt_env("TELNYX_API_KEY", ""))
  c = map_put(c, "telnyx_connection_id", opt_env("TELNYX_CONNECTION_ID", ""))
  c = map_put(c, "telnyx_from_number", opt_env("TELNYX_FROM_NUMBER", ""))
  c = map_put(c, "telnyx_stream_url", opt_env("TELNYX_STREAM_URL", ""))
  c = map_put(c, "telnyx_webhook_url", opt_env("TELNYX_WEBHOOK_URL", ""))
  c = map_put(c, "telnyx_public_key", opt_env("TELNYX_PUBLIC_KEY", ""))
  # audio
  c = map_put(c, "wire_format", wire)
  c = map_put(c, "openai_format", oa_format)
  # agent
  c = map_put(c, "agent_company", company)
  c = map_put(c, "agent_instructions", instr)
  c = map_put(c, "human_handoff_number", opt_env("HUMAN_HANDOFF_NUMBER", ""))
  # call guards (Rust CallConfig, config.rs:193). 0 disables.
  c = map_put(c, "max_duration_secs", env_int("CALL_MAX_DURATION_SECS", 600))
  c = map_put(c, "idle_timeout_secs", env_int("CALL_IDLE_TIMEOUT_SECS", 30))
  # compliance
  c = map_put(c, "bypass_calling_hours", env_bool("COMPLIANCE_BYPASS_CALLING_HOURS"))
  c
}

# convenience string getter with empty-string-as-nil semantics
fun get(c, key) {
  v = map_get(c, key)
  case v { nil -> "" _ -> v }
}

fun geti(c, key) {
  v = map_get(c, key)
  case v { nil -> 0 _ -> v }
}

# to_int — sw has no direct cast builtin guaranteed; parse manually so this
# stays portable across swc versions. Accepts an optional leading '-'.
fun to_int(s) {
  case string_starts_with(s, "-") {
    'true' -> 0 - to_int_pos(string_sub(s, 1, string_length(s) - 1))
    _ -> to_int_pos(s)
  }
}

fun to_int_pos(s) { to_int_acc(s, 0, 0) }

fun to_int_acc(s, i, acc) {
  if (i >= string_length(s)) { acc }
  else {
    ch = string_sub(s, i, 1)
    d = digit_val(ch)
    if (d < 0) { acc }
    else { to_int_acc(s, i + 1, acc * 10 + d) }
  }
}

fun digit_val(ch) {
  case ch {
    "0" -> 0  "1" -> 1  "2" -> 2  "3" -> 3  "4" -> 4
    "5" -> 5  "6" -> 6  "7" -> 7  "8" -> 8  "9" -> 9
    _ -> 0 - 1
  }
}

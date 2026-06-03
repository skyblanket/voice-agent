# Bridge.sw — THE CORE. One supervised sw process per call, bridging the Telnyx
# media WebSocket (server side) to the OpenAI Realtime WebSocket (client side).
#
# ── How the Rust maps to sw ─────────────────────────────────────────────────
# The Rust bridge (bridge.rs) spawns, per call: a carrier-writer task, a
# carrier-reader task, and a supervised OpenAI side — each socket gets ONE
# dedicated writer fed by a bounded mpsc channel so reader paths never contend
# for a sink. Barge-in flushes queued agent audio; a select! picks the first
# terminating condition (stream end / max-duration / idle).
#
# In sw that whole topology collapses into ONE process per call with a single
# selective-receive loop:
#
#   Telnyx → us : {'ws_message', conn, text}   (the WS *server* pushes it here)
#   OpenAI → us : {'wsc_message', oa, text}     (wsc_set_handler reader pushes it)
#
#   * "one writer task per socket"  -> the sw process IS the single writer for
#     BOTH sockets: only this process ever calls ws_send(conn,...) and
#     wsc_send(oa,...). No mutex, no channel — the mailbox serializes everything.
#   * "bounded channels / backpressure" -> the actor mailbox is the queue; the
#     runtime blocks the process between frames, so there is no busy-poll and no
#     added latency on the outbound (OpenAI→Telnyx) leg.
#   * "barge-in" -> on OpenAI speech_started we send a Telnyx `clear` to flush
#     queued agent audio; server-VAD cancels the in-flight response, so there is
#     no explicit response.cancel (matches the Rust, bridge.rs:428).
#   * "guards (max-duration, idle)" -> a `receive ... after IDLE_MS` arm fires
#     the idle watchdog; an absolute deadline is checked each turn against a
#     start timestamp (max-duration). Either ends the call + hangs up.
#   * "supervision / reconnect" -> the call process is started under a
#     'one_for_one' supervisor in Server.sw; a crash kills only this call. The
#     Rust's mid-call OpenAI reconnect is a known simplification here (documented
#     in the runbook): we end the call on wsc_close rather than reconnecting,
#     because a clean reconnect needs to re-buffer in-flight audio.
#
# Audio: for the g711_ulaw passthrough path (wire_format "pcmu") the base64
# payload is shuttled byte-for-byte — zero transcode, the hot path is pure
# string moves (bridge.rs WireFormat::Pcmu). For "pcm16" we transcode at the
# edges via Voice.ulaw_to_pcm16 / pcm16_to_ulaw + resample (swarmrt_audio.h).
#
# Tool dispatch: on response.done we pull function calls, run Tools.dispatch,
# return the result to the model, and perform the telephony side-effect
# (continue / hangup / transfer) — bridge.rs:467 handle_tool_call.

module Bridge

import Voice
import Tools
import Telnyx
import Recorder

export [start, call_init, session_update_full, build_state, ga_connect]

# Grace after end_call before hanging up the PSTN leg, so trailing goodbye audio
# flushes (bridge.rs:61 HANGUP_GRACE = 1500ms).
let hangup_grace_ms = 1500
# Greet anyway if session.updated isn't seen in this window (bridge.rs:65).
let greeting_fallback_ms = 2000

# ── entry: spawn one call process and hand it the WS connection ──────────────
# Called by the Server acceptor on the Telnyx `start` frame. `conn` is the WS
# server connection id, `state` is the per-call config bundle (build_state).
fun start(conn, stream_id, state) {
  spawn(call_init(conn, stream_id, state))
}

# build_state — bundle everything a call needs (Server builds this once and
# passes it in). Keys: oa_cfg (Config map), tx_cfg (Telnyx config map),
# db (handle), account_id, started_ms.
fun build_state(oa_cfg, tx_cfg, db, account_id) {
  s = map_new()
  s = map_put(s, "oa_cfg", oa_cfg)
  s = map_put(s, "tx_cfg", tx_cfg)
  s = map_put(s, "db", db)
  s = map_put(s, "account_id", account_id)
  map_put(s, "started_ms", timestamp())
}

# ── per-call init: open the private OpenAI Realtime client, configure, bridge ─
# Mirrors examples/voice_agent.sw call_init + bridge.rs OpenAiSide::drive setup.
fun call_init(conn, stream_id, state) {
  oa_cfg = map_get(state, "oa_cfg")
  oa = ga_connect(oa_cfg)
  case oa {
    nil ->
      print(f"[{stream_id}] OpenAI connect FAILED")
      ws_close(conn)
    _ ->
      # Configure the session: codec on each side, server-VAD turn detection
      # (drives barge-in), voice, persona, tools, caller transcription.
      wsc_send(oa, session_update_full(oa_cfg))
      # Push-deliver OpenAI frames into THIS mailbox as {'wsc_message', oa, text}.
      wsc_set_handler(oa, self())
      # Start the per-call recorder process (fire-and-forget transcript/events),
      # resolved to the call row by the media `start` frame's control id.
      rec = Recorder.start(map_get(state, "db"), map_get(state, "account_id"), map_get(state, "started_ms"))
      print(f"[{stream_id}] bridge live")
      # Greeting fallback: if session.updated never arrives, greet after 2s so
      # the caller is never met with silence (bridge.rs:579).
      schedule_greeting_fallback(oa)
      cs = init_call_state(conn, oa, stream_id, state, rec)
      bridge(cs)
  }
}

# ── GA Realtime connect — opens the wss client with the GA header set.
#
# We do NOT use Voice.realtime_connect here: it hardcodes `OpenAI-Beta:
# realtime=v1` (Voice.sw:58), but the GA interface explicitly does NOT send that
# header (realtime.rs:21-22). So the port builds the connection directly via the
# wsc_connect_tls builtin with GA headers:
#   Authorization: Bearer <key>              (required)
#   openai-safety-identifier: <id>           (optional, realtime.rs:15)
# The model is pinned via the ?model= query param (cannot be changed by
# session.update). Returns the wsc handle or nil. (swarmrt's Voice.sw is on the
# beta wire and can't be edited from this project, so the GA connect lives here —
# documented in the runbook as a swarmrt-Voice gap for GA.)
fun ga_connect(cfg) {
  model = map_get(cfg, "openai_model")
  url = f"{map_get(cfg, "openai_url")}?model={model}"
  wsc_connect_tls(url, ga_headers(cfg))
}

fun ga_headers(cfg) {
  base = [f"Authorization: Bearer {map_get(cfg, "openai_api_key")}"]
  sid = map_get(cfg, "openai_safety_identifier")
  case sid {
    "" -> base
    nil -> base
    _ -> list_append(base, f"openai-safety-identifier: {sid}")
  }
}

# ── session.update — the FULL GA config the Rust events.rs::session_update builds.
#
# This is the GA `gpt-realtime` wire contract (events.rs:40-90), NOT the old
# beta-flat shape. The nesting is load-bearing — a GA session rejects flat
# input_audio_format/output_audio_format and emits response.output_audio.delta
# (which the inbound handler matches). Concretely:
#   { "type":"session.update",
#     "session": {
#       "type":"realtime", "output_modalities":["audio"],
#       "audio": {
#         "input":  { "format":{...}, "transcription":{model,language[,delay]},
#                     "turn_detection":{...} },
#         "output": { "format":{...}, "voice":... } },
#       "instructions":..., "tools":[...4...], "tool_choice":"auto"
#       [, "reasoning":{effort}] [, "max_output_tokens":N] } }
# `openai_format` is the GA format OBJECT from Config (audio/pcmu | audio/pcm).
fun session_update_full(cfg) {
  fmt = map_get(cfg, "openai_format")
  vad = turn_detection(map_get(cfg, "openai_turn_detection"))
  tx_model = map_get(cfg, "openai_transcribe_model")
  # Caller transcription for the call record (events.rs:52). `delay` is valid
  # ONLY for *whisper transcribers (events.rs:73) — gate it on the model name so
  # other transcribers don't reject the unknown field.
  transcription0 = map_new()
  transcription0 = map_put(transcription0, "model", tx_model)
  transcription0 = map_put(transcription0, "language", "hi")
  transcription = case string_contains(tx_model, "whisper") {
    'true' ->
      d = map_get(cfg, "openai_transcribe_delay")
      case d { "" -> transcription0 nil -> transcription0 _ -> map_put(transcription0, "delay", d) }
    _ -> transcription0
  }

  audio_in = map_new()
  audio_in = map_put(audio_in, "format", fmt)
  audio_in = map_put(audio_in, "transcription", transcription)
  audio_in = map_put(audio_in, "turn_detection", vad)

  audio_out = map_new()
  audio_out = map_put(audio_out, "format", fmt)
  audio_out = map_put(audio_out, "voice", map_get(cfg, "openai_voice"))

  audio = map_put(map_put(map_new(), "input", audio_in), "output", audio_out)

  sess = map_new()
  sess = map_put(sess, "type", "realtime")
  sess = map_put(sess, "output_modalities", ["audio"])
  sess = map_put(sess, "audio", audio)
  sess = map_put(sess, "instructions", map_get(cfg, "agent_instructions"))
  sess = map_put(sess, "tools", Tools.definitions())
  sess = map_put(sess, "tool_choice", "auto")

  # Optional, model-gated keys — omitted entirely unless set (events.rs:81-87),
  # because mini rejects an unknown `reasoning` key and an explicit cap is opt-in.
  effort = map_get(cfg, "openai_reasoning_effort")
  sess = case effort { "" -> sess nil -> sess _ -> map_put(sess, "reasoning", %{effort: effort}) }
  maxtok = map_get(cfg, "openai_max_output_tokens")
  sess = if (maxtok > 0) { map_put(sess, "max_output_tokens", maxtok) } else { sess }

  json_encode(map_put(map_put(map_new(), "type", "session.update"), "session", sess))
}

# Turn-detection config (events.rs:95). server_vad = silence-timer with tuning;
# semantic_vad = content-aware (the spec default). Both emit speech_started, so
# barge-in works either way.
fun turn_detection(mode) {
  case mode {
    "server_vad" -> %{type: "server_vad", threshold: 0.5, prefix_padding_ms: 300, silence_duration_ms: 200}
    _ -> %{type: "semantic_vad"}
  }
}

# ── per-call mutable state (carried as the recursion arg) ────────────────────
# Mirrors the Arc<Mutex<...>> bag the Rust threads through OpenAiSide:
#   conn, oa, sid, state, rec, ccid (learned from media start), greeted,
#   agent_audio_pending, last_activity_ms.
fun init_call_state(conn, oa, sid, state, rec) {
  s = map_new()
  s = map_put(s, "conn", conn)
  s = map_put(s, "oa", oa)
  s = map_put(s, "sid", sid)
  s = map_put(s, "state", state)
  s = map_put(s, "rec", rec)
  s = map_put(s, "ccid", "")
  s = map_put(s, "greeted", 'false')
  s = map_put(s, "agent_audio_pending", 'false')
  map_put(s, "last_activity_ms", timestamp())
}

fun cs_get(cs, k) { map_get(cs, k) }
fun cs_set(cs, k, v) { map_put(cs, k, v) }

# Idle timeout in ms (0 disables). Used as the `after` arm bound.
fun idle_ms(cs) {
  secs = map_get(map_get(cs_get(cs, "state"), "oa_cfg"), "idle_timeout_secs")
  secs * 1000
}

fun max_dur_ms(cs) {
  secs = map_get(map_get(cs_get(cs, "state"), "oa_cfg"), "max_duration_secs")
  secs * 1000
}

# ── THE BRIDGE LOOP ─────────────────────────────────────────────────────────
# Two async streams interleaved in ONE process, both as mailbox messages, plus
# the idle/greeting timers. Selective receive blocks until EITHER side has a
# frame — no busy-poll, no added outbound latency.
fun bridge(cs) {
  # max-duration guard: checked each turn (bridge.rs:144 select! arm).
  md = max_dur_ms(cs)
  elapsed = timestamp() - map_get(cs_get(cs, "state"), "started_ms")
  if ((md > 0) && (elapsed >= md)) {
    end_call(cs, "max call duration reached")
  } else {
    bridge_recv(cs)
  }
}

fun bridge_recv(cs) {
  conn = cs_get(cs, "conn")
  oa = cs_get(cs, "oa")
  sid = cs_get(cs, "sid")
  im = idle_ms(cs)
  # `after 0` would fire immediately; when idle guard is disabled use a long
  # poll tick so the max-duration check still runs periodically.
  wait = if (im > 0) { im } else { 30000 }
  receive {
    # ----- inbound: caller audio + control from Telnyx -----
    {'ws_message', conn2, text} ->
      handle_telnyx(cs_set(cs, "conn", conn2), text)
    {'ws_close', _c} ->
      print(f"[{sid}] telnyx socket closed")
      end_call(cs, "carrier stream ended")
    # ----- outbound: OpenAI audio/events pushed to our mailbox -----
    {'wsc_message', _oa, text} ->
      handle_openai(cs, text)
    {'wsc_close', _oa2} ->
      print(f"[{sid}] openai socket closed")
      end_call(cs, "openai side ended")
    # ----- internal: greeting fallback fired -----
    {'greet_now'} ->
      cs2 = maybe_greet(cs)
      bridge(cs2)
    after wait {
      # idle watchdog (bridge.rs:592). Only fires as a real timeout when the
      # idle guard is enabled AND no audio flowed for `im`.
      now = timestamp()
      idle_for = now - cs_get(cs, "last_activity_ms")
      if ((im > 0) && (idle_for >= im)) {
        end_call(cs, "idle timeout")
      } else {
        bridge(cs)
      }
    }
  }
}

# ── Telnyx inbound handling ─────────────────────────────────────────────────
fun handle_telnyx(cs, text) {
  ev = Telnyx.parse_inbound(text)
  case map_get(ev, "kind") {
    "start" ->
      ccid = map_get(ev, "call_control_id")
      print(f"[{cs_get(cs, "sid")}] media start ccid={ccid}")
      Recorder.resolve(cs_get(cs, "rec"), ccid)
      bridge(cs_set(cs, "ccid", ccid))
    "audio" ->
      # Defense-in-depth echo guard: never forward the agent's own outbound
      # track to the model (bridge.rs:214).
      case map_get(ev, "is_outbound") {
        'true' -> bridge(cs)
        _ ->
          b64 = map_get(ev, "payload")
          # passthrough (pcmu) vs transcode (pcm16) at the inbound edge.
          audio = telnyx_to_openai(cs, b64)
          wsc_send(cs_get(cs, "oa"), Voice.realtime_append(audio))
          bridge(cs_set(cs, "last_activity_ms", timestamp()))
      }
    "stop" ->
      print(f"[{cs_get(cs, "sid")}] caller hung up")
      end_call(cs, "carrier signalled stop")
    _ ->
      bridge(cs)
  }
}

# ── OpenAI inbound handling ─────────────────────────────────────────────────
# Returns by tail-calling bridge(cs') or end_call. Mirrors handle_event
# (bridge.rs:393).
fun handle_openai(cs, text) {
  oa = cs_get(cs, "oa")
  conn = cs_get(cs, "conn")
  rec = cs_get(cs, "rec")
  case Voice.openai_type(text) {
    "session.updated" ->
      # Greet exactly once on the ack (bridge.rs:401).
      bridge(maybe_greet(cs))

    "response.output_audio.delta" ->
      # Cert: stamp the first agent-audio chunk of each response (voice onset).
      cs2 = case cs_get(cs, "agent_audio_pending") {
        'true' ->
          Recorder.event(rec, "agent_audio_started", "")
          cs_set(cs, "agent_audio_pending", 'false')
        _ -> cs
      }
      b64 = Voice.frame_field(text, "delta")
      out = openai_to_telnyx(cs2, b64)
      ws_send(conn, Voice.telnyx_media(out))
      bridge(cs_set(cs2, "last_activity_ms", timestamp()))

    # Some Realtime API revisions emit "response.audio.delta" (no output_) —
    # accept both so the audio path is robust to the version churn the Rust
    # warns about in events.rs.
    "response.audio.delta" ->
      cs2 = case cs_get(cs, "agent_audio_pending") {
        'true' -> Recorder.event(rec, "agent_audio_started", "") ; cs_set(cs, "agent_audio_pending", 'false')
        _ -> cs
      }
      b64 = Voice.frame_field(text, "delta")
      out = openai_to_telnyx(cs2, b64)
      ws_send(conn, Voice.telnyx_media(out))
      bridge(cs_set(cs2, "last_activity_ms", timestamp()))

    "input_audio_buffer.speech_started" ->
      # BARGE-IN (bridge.rs:427): flush the queued agent audio on the carrier with
      # a Telnyx `clear`. We do NOT send an explicit response.cancel: the Rust
      # relies on OpenAI's server-VAD to cancel the in-flight response itself
      # (bridge.rs:20-21 — "server VAD cancels the in-flight response"), and an
      # extra response.cancel is redundant under server_vad. This matches the Rust
      # exactly — the carrier clear is the only barge-in action it takes.
      Recorder.event(rec, "speech_started", "")
      ws_send(conn, Voice.telnyx_clear())
      Recorder.event(rec, "barge_in_clear", "")
      bridge(cs)

    "input_audio_buffer.speech_stopped" ->
      # Start of the voice-to-voice latency window; arm the next agent chunk.
      Recorder.event(rec, "speech_stopped", "")
      bridge(cs_set(cs, "agent_audio_pending", 'true'))

    "input_audio_buffer.committed" ->
      Recorder.event(rec, "input_committed", "")
      bridge(cs)

    "conversation.item.input_audio_transcription.completed" ->
      tr = Voice.frame_field(text, "transcript")
      print(f"[{cs_get(cs, "sid")}] caller: {tr}")
      Recorder.turn(rec, "caller", tr)
      bridge(cs)

    "response.output_audio_transcript.done" ->
      tr = Voice.frame_field(text, "transcript")
      print(f"[{cs_get(cs, "sid")}] agent: {tr}")
      Recorder.turn(rec, "agent", tr)
      bridge(cs)

    "response.done" ->
      # Pull any function calls and dispatch them (bridge.rs:454).
      calls = function_calls(text)
      handle_tool_calls(cs, calls)

    "error" ->
      print(f"[{cs_get(cs, "sid")}] OA error: {text}")
      bridge(cs)

    _ ->
      bridge(cs)
  }
}

# ── greeting ────────────────────────────────────────────────────────────────
# Exactly-once greeting (compare-and-set on the `greeted` flag, bridge.rs:360).
fun maybe_greet(cs) {
  case cs_get(cs, "greeted") {
    'true' -> cs
    _ ->
      wsc_send(cs_get(cs, "oa"), Voice.realtime_create_response())
      cs_set(cs, "greeted", 'true')
  }
}

# Fire {'greet_now'} to self after the fallback window (bridge.rs:579). A tiny
# helper process sleeps then messages the bridge; if already greeted it's a
# no-op when maybe_greet runs.
fun schedule_greeting_fallback(oa) {
  me = self()
  spawn(greet_timer(me))
}

fun greet_timer(target) {
  sleep(greeting_fallback_ms)
  send(target, {'greet_now'})
}

# ── tool dispatch ───────────────────────────────────────────────────────────
# Run each function call: feed result back to the model, then carry out the
# telephony side-effect. (bridge.rs:467 handle_tool_call.)
fun handle_tool_calls(cs, calls) {
  case calls {
    [] -> bridge(cs)
    [c | rest] ->
      cs2 = run_one_tool(cs, c)
      # If end_call asked us to hang up we may already be tearing down; the
      # 'ended' marker short-circuits.
      case map_get(cs2, "ended") {
        'true' -> 'done'
        _ -> handle_tool_calls(cs2, rest)
      }
  }
}

fun run_one_tool(cs, call) {
  oa = cs_get(cs, "oa")
  rec = cs_get(cs, "rec")
  name = map_get(call, "name")
  call_id = map_get(call, "call_id")
  args_raw = map_get(call, "arguments")
  args = case args_raw { "" -> map_new() nil -> map_new() _ -> safe_decode(args_raw) }

  # Cert: record which tool fired (bridge.rs:470).
  Recorder.event(rec, "tool_call", json_encode(%{name: name}))

  # The warm-transfer target comes from the loaded config (oa_cfg bundle).
  handoff_num = map_get(map_get(cs_get(cs, "state"), "oa_cfg"), "human_handoff_number")
  dispatched = Tools.dispatch(name, args, handoff_num)
  output = elem(dispatched, 0)
  action = elem(dispatched, 1)

  # Always return the result so the model's conversation state stays consistent
  # (bridge.rs:481).
  wsc_send(oa, function_call_output(call_id, output))

  case action {
    {'continue'} ->
      # Let the model narrate the tool result (bridge.rs:490).
      wsc_send(oa, Voice.realtime_create_response())
      cs
    {'hangup', opt_out} ->
      perform_hangup(cs, opt_out)
    {'transfer', to} ->
      perform_transfer(cs, to)
    _ -> cs
  }
}

# end_call: honor opt-out (add callee to DNC), let goodbye flush, then hang up
# the PSTN leg and end the call (bridge.rs:497).
fun perform_hangup(cs, opt_out) {
  rec = cs_get(cs, "rec")
  case opt_out { 'true' -> Recorder.opt_out(rec) _ -> 'ok' }
  ccid = cs_get(cs, "ccid")
  tx_cfg = map_get(cs_get(cs, "state"), "tx_cfg")
  # grace so trailing goodbye audio flushes, then hang up + end (bridge.rs:506).
  sleep(hangup_grace_ms)
  case ccid {
    "" -> print(f"[{cs_get(cs, "sid")}] end_call but no ccid yet")
    _ -> Telnyx.hangup(tx_cfg, ccid)
  }
  end_call(cs, "ended by agent")
  cs_set(cs, "ended", 'true')
}

fun perform_transfer(cs, to) {
  ccid = cs_get(cs, "ccid")
  tx_cfg = map_get(cs_get(cs, "state"), "tx_cfg")
  from = map_get(tx_cfg, "from_number")
  case ccid {
    "" -> print(f"[{cs_get(cs, "sid")}] handoff but no ccid yet")
    _ ->
      r = Telnyx.transfer(tx_cfg, ccid, to, from)
      print(f"[{cs_get(cs, "sid")}] warm-transfer to {to}: {r}")
  }
  cs
}

# ── teardown ────────────────────────────────────────────────────────────────
# Hang up the PSTN leg if still up, finalize the call record, close both
# sockets. Mirrors bridge.rs:148 teardown.
fun end_call(cs, reason) {
  sid = cs_get(cs, "sid")
  print(f"[{sid}] call ended: {reason}")
  ccid = cs_get(cs, "ccid")
  tx_cfg = map_get(cs_get(cs, "state"), "tx_cfg")
  # Best-effort hangup for the guard cases where neither side closed itself.
  case ccid { "" -> 'ok' _ -> Telnyx.hangup(tx_cfg, ccid) }
  # Finalize the call record (duration + metered cost). bridge.rs:165.
  started = map_get(cs_get(cs, "state"), "started_ms")
  dur_secs = (timestamp() - started) / 1000
  Recorder.finalize(cs_get(cs, "rec"), reason, dur_secs)
  wsc_close(cs_get(cs, "oa"))
  ws_close(cs_get(cs, "conn"))
  'done'
}

# ── audio edge transcode (passthrough vs pcm16) ─────────────────────────────
# pcmu: identity (the hot path — base64 µ-law stays ASCII end-to-end).
# pcm16: telnyx µ-law 8k -> OpenAI PCM16 24k (inbound), and reverse (outbound).
fun telnyx_to_openai(cs, b64) {
  wf = map_get(map_get(cs_get(cs, "state"), "oa_cfg"), "wire_format")
  case wf {
    "pcm16" -> Voice.resample(Voice.ulaw_to_pcm16(b64), 8000, 24000)
    _ -> b64
  }
}

fun openai_to_telnyx(cs, b64) {
  wf = map_get(map_get(cs_get(cs, "state"), "oa_cfg"), "wire_format")
  case wf {
    "pcm16" -> Voice.pcm16_to_ulaw(Voice.resample(b64, 24000, 8000))
    _ -> b64
  }
}

# ── OpenAI event helpers (port of events.rs FunctionCall extraction +
#    function_call_output builder) ──────────────────────────────────────────

# function_calls(text) -> list of %{name, call_id, arguments} from response.done
# (events.rs:219 ResponseBody::function_calls — filter output items of type
# "function_call").
fun function_calls(text) {
  decoded = json_decode(text)
  resp = map_get(decoded, "response")
  case resp {
    nil -> []
    _ ->
      output = map_get(resp, "output")
      case output { nil -> [] _ -> filter_function_calls(output, []) }
  }
}

fun filter_function_calls(items, acc) {
  case items {
    [] -> acc
    [it | rest] ->
      case map_get(it, "type") {
        "function_call" ->
          fc = %{
            name: sval(map_get(it, "name")),
            call_id: sval(map_get(it, "call_id")),
            arguments: sval(map_get(it, "arguments"))
          }
          filter_function_calls(rest, list_append(acc, fc))
        _ -> filter_function_calls(rest, acc)
      }
  }
}

# conversation.item.create wrapping a function_call_output (events.rs:124).
fun function_call_output(call_id, output_json) {
  item = map_new()
  item = map_put(item, "type", "function_call_output")
  item = map_put(item, "call_id", call_id)
  item = map_put(item, "output", output_json)
  ev = map_new()
  ev = map_put(ev, "type", "conversation.item.create")
  json_encode(map_put(ev, "item", item))
}

fun safe_decode(s) {
  d = json_decode(s)
  case d { nil -> map_new() _ -> d }
}

fun sval(v) { case v { nil -> "" _ -> v } }

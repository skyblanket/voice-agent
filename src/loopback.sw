# loopback.sw — LIVE on-box proof of the REAL per-call bridge, NO creds, NO TLS.
#
# Drives the GENUINE Server.acceptor_loop + Bridge (the real port code, unmodified)
# with two stand-ins for the endpoints we don't have creds for:
#   * Telnyx  : a plaintext ws:// client (wsc_connect) — exactly the frames Telnyx
#               sends to our media WS server.
#   * OpenAI  : a separate-process mock Realtime server (src/oa_mock.sw) that the
#               REAL Bridge reaches via Bridge.ga_connect -> wsc_connect_tls
#               (GA headers: Authorization Bearer, no OpenAI-Beta). In a non-TLS
#               swc build wsc_connect_tls still drives ws:// + headers
#               (swarmrt_builtins_studio.h:40), so the real GA OpenAI code path runs.
#
# CRITICAL TOPOLOGY NOTE (a swarmrt finding — see RUNBOOK gap "in-VM connect"):
#   OpenAI MUST be a SEPARATE OS process. swarmrt's wsc_connect handshake uses a
#   blocking recv() on a scheduler thread; if the mock OpenAI server lives in the
#   SAME VM as the bridge, the in-VM connect deadlocks against the server's own
#   accept/handshake servicing. In production OpenAI is remote, so this is a test
#   harness constraint, not a bridge bug — proven by run_loopback.sh which starts
#   oa_mock as its own process. This file is the orchestrator the script wraps:
#   it runs the REAL server + the Telnyx caller, and asserts the audio loop.
#
#   Telnyx caller (wsc) ─ws://:8090/telnyx/media→ REAL Server.acceptor_loop
#        (this file)                                      │ spawn per-call
#        ▲                                                ▼
#        └──────── outbound media / clear ──────── REAL Bridge ──wsc_connect_tls──▶
#                                                            ws://:8091  oa_mock (own VM)
#
# Asserts: caller audio "QUJD" echoes back out as a Telnyx `media` frame with the
# SAME payload (full Telnyx→OA→Telnyx audio loop) and barge-in yields a `clear`.

module Main

import Server
import Telnyx
import Voice
import Db

let tx_port = 8090

# ── mock Telnyx WS client: dials our server, plays a real call script ─────────
fun mock_telnyx(report) {
  url = f"ws://127.0.0.1:{tx_port}/telnyx/media"
  c = wsc_connect(url)
  case c {
    nil -> send(report, {'tx_fail', "could not connect to voice-agent server"})
    _ ->
      wsc_set_handler(c, self())
      wsc_send(c, json_encode(%{event: "connected"}))
      start = %{
        event: "start",
        stream_id: "stream-loopback-1",
        start: %{call_control_id: "v3:loopback-ccid", from: "+13125550000", to: "+13125551234"}
      }
      wsc_send(c, json_encode(start))
      sleep(900)   # let the bridge connect to oa_mock + session.update + greet
      # caller audio on the inbound track ("ABC" -> base64 "QUJD")
      wsc_send(c, json_encode(%{event: "media", media: %{track: "inbound", payload: "QUJD"}}))
      collect(report, c, [])
  }
}

fun collect(report, c, seen) {
  receive {
    {'wsc_message', _h, text} ->
      ev = Voice.telnyx_event(text)
      m = map_get(json_decode(text), "media")
      pl = case m { nil -> "" _ -> Voice.frame_field(json_encode(m), "payload") }
      tag = case ev {
        "media" -> ({'media', pl})
        "clear" -> ({'clear'})
        _ -> ({'other', ev})
      }
      collect(report, c, list_append(seen, tag))
    {'wsc_close', _h} ->
      send(report, {'tx_done', seen})
    after 1500 {
      send(report, {'tx_done', seen})
    }
  }
}

# ── report collector + assertions ─────────────────────────────────────────────
fun report_init() {
  receive {
    {'tx_fail', why} ->
      print(f"FAIL loopback: telnyx client could not reach server: {why}")
      sys_exit(1)
    {'tx_done', frames} -> finish(frames)
    after 8000 {
      print("FAIL loopback: timed out (is oa_mock running on :8091?)")
      sys_exit(1)
    }
  }
}

fun finish(frames) {
  print("")
  print("── loopback results (real Server + real Bridge, oa_mock in own VM) ──")
  fails = 0
  echoed = has_media(frames, "QUJD")
  cleared = has_clear(frames)
  fails = fails + chk("L_caller_audio_echoed_out_as_telnyx_media", echoed, 'true')
  fails = fails + chk("L_bargein_produced_telnyx_clear", cleared, 'true')
  print("")
  if (fails == 0) { print("LOOPBACK PASSED — full Telnyx→bridge→OpenAI→Telnyx audio loop verified") ; sys_exit(0) }
  else {
    print(f"{fails} LOOPBACK CHECK(S) FAILED")
    print(f"frames seen: {to_string(frames)}")
    sys_exit(1)
  }
}

fun chk(name, actual, expected) {
  if (actual == expected) { print(f"PASS {name}") ; 0 }
  else { print(f"FAIL {name}: expected {to_string(expected)}, got {to_string(actual)}") ; 1 }
}

fun has_media(frames, payload) {
  case frames {
    [] -> 'false'
    [h | t] -> case h { {'media', p} -> if (p == payload) { 'true' } else { has_media(t, payload) }  _ -> has_media(t, payload) }
  }
}
fun has_clear(frames) {
  case frames {
    [] -> 'false'
    [h | t] -> case h { {'clear'} -> 'true' _ -> has_clear(t) }
  }
}

# ── wiring: REAL server pointed at the external oa_mock, then the caller ──────
fun main() {
  report = spawn(report_init())

  cfg = loopback_cfg()
  db = Db.open(":memory:")
  Db.create_account(db, "default", "default", "@0ms")
  tx_cfg = loopback_tx_cfg()
  state = map_new()
  state = map_put(state, "cfg", cfg)
  state = map_put(state, "tx_cfg", tx_cfg)
  state = map_put(state, "db", db)
  state = map_put(state, "account_id", "default")

  spawn(server_run(state))
  sleep(300)
  spawn(mock_telnyx(report))
  receive { 'never' -> 'done' }
}

fun server_run(state) {
  http_listen(tx_port)
  Server.acceptor_loop(state)
}

# pcmu => g711_ulaw passthrough so the echoed payload is byte-identical.
fun loopback_cfg() {
  c = map_new()
  c = map_put(c, "bind_port", tx_port)
  c = map_put(c, "api_auth_token", "")
  c = map_put(c, "db_path", ":memory:")
  c = map_put(c, "openai_api_key", "sk-loopback-fake")
  c = map_put(c, "openai_url", "ws://127.0.0.1:8091/v1/realtime")
  c = map_put(c, "openai_model", "gpt-realtime")
  c = map_put(c, "openai_voice", "marin")
  c = map_put(c, "openai_transcribe_model", "gpt-realtime-whisper")
  c = map_put(c, "openai_transcribe_delay", "medium")
  c = map_put(c, "openai_turn_detection", "server_vad")
  c = map_put(c, "openai_safety_identifier", "")
  c = map_put(c, "openai_reasoning_effort", "")
  c = map_put(c, "openai_max_output_tokens", 0)
  c = map_put(c, "wire_format", "pcmu")
  # GA format object (pcmu passthrough) — must match Bridge.session_update_full.
  c = map_put(c, "openai_format", %{type: "audio/pcmu"})
  c = map_put(c, "agent_company", "Loopback Logistics")
  c = map_put(c, "agent_instructions", "You are a test agent.")
  c = map_put(c, "human_handoff_number", "")
  c = map_put(c, "max_duration_secs", 600)
  c = map_put(c, "idle_timeout_secs", 0)
  c
}

fun loopback_tx_cfg() {
  c = map_new()
  c = map_put(c, "api_key", "")
  c = map_put(c, "connection_id", "")
  c = map_put(c, "from_number", "+13125550000")
  c = map_put(c, "stream_url", "")
  c = map_put(c, "webhook_url", "")
  c = map_put(c, "public_key", "")
  c
}

# Main.sw — binary entrypoint. Ports main.rs's small CLI (serve / call /
# preflight). swarmrt has NO argv builtin (a documented gap), so the subcommand
# is selected by the VA_MODE env var instead of a positional arg:
#
#   VA_MODE=serve      ./voice-agent     # run the HTTP/WS server (default)
#   VA_MODE=call  VA_TO=+1312...  ./voice-agent   # place one outbound call
#   VA_MODE=preflight  ./voice-agent     # open a Realtime session, confirm config
#
# The whole call engine is started under a supervisor so a crash in the acceptor
# (or any single call) is contained and restarted — the OTP "let it crash" model
# replacing the Rust's per-task error handling.

module Main

import Config
import Server
import Telnyx
import Compliance
import Db
import Bridge
import Voice

fun main() {
  cfg = Config.load()
  mode = Config.opt_env("VA_MODE", "serve")
  case mode {
    "serve" -> serve(cfg)
    "call" -> place_call(cfg, Config.opt_env("VA_TO", ""))
    "preflight" -> preflight(cfg)
    _ ->
      print(f"unknown VA_MODE '{mode}' — use serve | call | preflight")
      sys_exit(1)
  }
}

# serve — supervise the acceptor so a crash restarts it (app.rs serve + the OTP
# supervision the runbook describes). main parks forever.
fun serve(cfg) {
  sup = supervise('one_for_one', [
    {'voice_acceptor', fun() { Server.serve(cfg) }, 'permanent'}
  ])
  print(f"voice-agent supervisor: {sup}")
  receive { 'never' -> 'done' }   # park main forever
}

# call — place a single outbound call, gated by compliance (main.rs:70).
fun place_call(cfg, to) {
  case to {
    "" -> print("VA_TO is required for VA_MODE=call") ; sys_exit(1)
    _ ->
      db = Db.open(Config.get(cfg, "db_path"))
      Db.create_account(db, "default", "default", f"@{timestamp()}ms")
      tx_cfg = Telnyx.telnyx_config()
      is_supp = Db.is_suppressed(db, to, "default")
      policy = build_policy(cfg, db, to)
      decision = Compliance.evaluate(to, is_supp, policy)
      case decision {
        {'deny', reasons} ->
          codes = Compliance.reasons_to_codes(reasons)
          print(f"call blocked by compliance policy: {codes}")
          sys_exit(1)
        _ ->
          r = Telnyx.dial(tx_cfg, to)
          case map_get(r, "error") {
            nil ->
              print(f"call_control_id: {map_get(r, "call_control_id")}")
              print(f"call_session_id: {map_get(r, "call_session_id")}")
            _ ->
              print(f"dial failed: {map_get(r, "error")}")
              sys_exit(1)
          }
      }
  }
}

fun build_policy(cfg, db, to) {
  p = map_put(map_new(), "require_consent", 'false')
  p = map_put(p, "allow_unknown_country", 'false')
  bp = map_get(cfg, "bypass_calling_hours")
  p = map_put(p, "bypass_calling_hours", case bp { 'true' -> 'true' _ -> 'false' })
  map_put(p, "has_consent", Db.has_consent(db, to, "default", f"@{timestamp()}ms"))
}

# preflight — open a real GA Realtime session, send the FULL session.update, wait
# for the session.updated ack (main.rs:99). Validates OPENAI_API_KEY + model
# access + the EXACT GA session shape the bridge will use, WITHOUT any telephony
# or phone charge. Needs a TLS swc build. Reuses Bridge.ga_connect /
# Bridge.session_update_full so preflight tests the real wire, not a stand-in.
fun preflight(cfg) {
  print(f"opening OpenAI Realtime session (model={Config.get(cfg, "openai_model")})...")
  oa = Bridge.ga_connect(cfg)
  case oa {
    nil -> print("connect FAILED (check OPENAI_API_KEY, model access, TLS build)") ; sys_exit(1)
    _ ->
      wsc_send(oa, Bridge.session_update_full(cfg))
      wsc_set_handler(oa, self())
      preflight_wait(oa, cfg, timestamp())
  }
}

fun preflight_wait(oa, cfg, started) {
  if ((timestamp() - started) > 15000) {
    print("timed out waiting for session.updated (15s)")
    sys_exit(1)
  } else {
    receive {
      {'wsc_message', _oa, text} ->
        case Voice.openai_type(text) {
          "session.updated" ->
            print("preflight OK — Realtime session configured")
            print(f"   model: {Config.get(cfg, "openai_model")}")
            print(f"   voice: {Config.get(cfg, "openai_voice")}")
            'ok'
          "error" ->
            print(f"OpenAI returned an error: {text}")
            sys_exit(1)
          _ -> preflight_wait(oa, cfg, started)
        }
      {'wsc_close', _oa2} ->
        print("realtime stream closed before session.updated")
        sys_exit(1)
      after 2000 {
        preflight_wait(oa, cfg, started)
      }
    }
  }
}

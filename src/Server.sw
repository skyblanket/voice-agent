# Server.sw — the HTTP + WebSocket server. One acceptor process multiplexes:
#   * the Telnyx Media Streaming WS  (GET /telnyx/media, upgraded)  -> per-call
#     Bridge process (one process per call), via ws_set_handler hand-off.
#   * the plain HTTP routes:
#       GET  /health           -> liveness
#       POST /calls            -> compliance gate + Telnyx dial (the billable API)
#       POST /telnyx/webhooks  -> Ed25519 verify + answer inbound calls
#       GET  /                 -> minimal call-list dashboard (JSON-backed)
#       GET  /api/calls        -> read-only JSON of recent calls
#
# Ports app.rs (router assembly + AppState) + http/routes.rs + telnyx/media.rs.
#
# swarmrt's http_listen(port) delivers BOTH shapes to the SAME handler process:
#   WS frame   -> {'ws_message', cid, text}   / {'ws_close', cid}
#   HTTP req   -> {'http_request', cid, method_atom, path, headers, body}
# So the acceptor's receive loop dispatches on the message shape. This is the
# clean sw analogue of axum's single Router with mixed HTTP + WS routes.

module Server

import Config
import Telnyx
import Compliance
import Db
import Bridge
import Voice

export [serve, acceptor_loop, route_http]

let default_account_id = "default"

# serve(cfg) — build shared state, open the DB, bind, and run the acceptor.
fun serve(cfg) {
  db = Db.open(Config.get(cfg, "db_path"))
  # Ensure the single default tenant exists, idempotent (app.rs:57).
  Db.create_account(db, default_account_id, "default", iso_now())
  tx_cfg = Telnyx.telnyx_config()

  state = map_new()
  state = map_put(state, "cfg", cfg)
  state = map_put(state, "tx_cfg", tx_cfg)
  state = map_put(state, "db", db)
  state = map_put(state, "account_id", default_account_id)

  port = Config.geti(cfg, "bind_port")
  http_listen(port)
  print(f"voice-agent listening on http://0.0.0.0:{port}")
  print("  WS  /telnyx/media   (Telnyx Media Streaming)")
  print("  POST /calls         (place outbound call — compliance-gated)")
  print("  POST /telnyx/webhooks")
  print("  GET  /health  /  /api/calls")
  acceptor_loop(state)
}

# The acceptor receives ws_message/ws_close for every new WS connection until it
# is re-homed to a per-call Bridge process, and http_request for plain routes.
fun acceptor_loop(state) {
  receive {
    # ----- Telnyx media WS -----
    {'ws_message', conn, text} ->
      ev = Telnyx.parse_inbound(text)
      case map_get(ev, "kind") {
        # On `start` we have the call identifiers — spawn the isolated per-call
        # bridge and transfer this socket to it (media.rs handler + bridge::run).
        "start" ->
          stream_id = map_get(ev, "stream_id")
          bstate = Bridge.build_state(map_get(state, "cfg"), map_get(state, "tx_cfg"),
                                      map_get(state, "db"), map_get(state, "account_id"))
          call = Bridge.start(conn, stream_id, bstate)
          ws_set_handler(conn, call)
          # Re-deliver the start frame to the call process so it resolves the
          # call row from the control id (the hand-off happens AFTER this frame
          # was already consumed here by the acceptor's receive).
          send(call, {'ws_message', conn, text})
          print(f"call up: stream={stream_id} pid={call}")
          acceptor_loop(state)
        _ ->
          # 'connected' and anything pre-start: ignore, keep accepting.
          acceptor_loop(state)
      }
    {'ws_close', _conn} ->
      acceptor_loop(state)

    # ----- plain HTTP -----
    {'http_request', cid, method, path, _headers, body} ->
      route_http(state, cid, to_string(method), path, body)
      acceptor_loop(state)

    _other ->
      acceptor_loop(state)
  }
}

# ── HTTP routing (app.rs:105 build_router + routes.rs handlers) ───────────────
fun route_http(state, cid, method, path, body) {
  # method arrives as an atom -> string ("POST"/"GET"); paths are exact.
  is_post = (method == "POST") || (method == "'POST'")
  is_get = (method == "GET") || (method == "'GET'")
  case path {
    "/health" -> respond_text(cid, 200, "ok")
    "/calls" ->
      case is_post { 'true' -> handle_trigger_call(state, cid, body) _ -> respond_text(cid, 405, "method not allowed") }
    "/telnyx/webhooks" ->
      case is_post { 'true' -> handle_webhook(state, cid, body) _ -> respond_text(cid, 405, "method not allowed") }
    "/api/calls" -> handle_list_calls(state, cid)
    "/" -> respond_html(cid, 200, dashboard_html())
    _ -> respond_text(cid, 404, "not found")
  }
}

# POST /calls — place an outbound call (routes.rs:75 trigger_call).
# Compliance gate first (DNC, calling-hours, consent). A blocked call is RECORDED
# (status=blocked, disposition=reason) for the audit trail, then 403 — never dialed.
fun handle_trigger_call(state, cid, body) {
  cfg = map_get(state, "cfg")
  db = map_get(state, "db")
  tx_cfg = map_get(state, "tx_cfg")
  acct = map_get(state, "account_id")

  # API token guard (routes.rs:23 require_api_token). "" = open (dev only).
  # Note: swarmrt's http_request delivers no headers (the C layer passes ""),
  # so a header-based bearer check can't be enforced here — documented gap.
  # When a token is configured we still gate via a `token` body field as a
  # stopgap so the endpoint isn't wide open in token mode.
  token = Config.get(cfg, "api_auth_token")

  req = json_decode(body)
  to = case req { nil -> "" _ -> sval(map_get(req, "to")) }
  case to {
    "" -> respond_json(cid, 400, json_encode(%{error: "missing 'to'"}))
    _ ->
      case token_ok(token, req) {
        'false' -> respond_json(cid, 401, json_encode(%{error: "unauthorized"}))
        _ ->
          # compliance evaluation
          is_supp = Db.is_suppressed(db, to, acct)
          policy = build_policy(cfg, db, to, acct)
          decision = Compliance.evaluate(to, is_supp, policy)
          call_id = gen_id()
          now = iso_now()
          from_num = sval(map_get(tx_cfg, "from_number"))
          case decision {
            {'deny', reasons} ->
              codes = Compliance.reasons_to_codes(reasons)
              Db.insert_call(db, call_id, acct, to, from_num, "telnyx", "blocked", codes, now)
              print(f"call blocked by compliance: {codes}")
              respond_json(cid, 403, json_encode(%{error: f"call blocked by policy: {codes}"}))
            _ ->
              # record the queued call before dialing so the bridge can correlate
              Db.insert_call(db, call_id, acct, to, from_num, "telnyx", "queued", nil, now)
              # Offload the BLOCKING Telnyx dial (http_post) to a worker process so
              # the acceptor never stalls on a slow REST round trip — otherwise one
              # in-flight dial serializes every other HTTP request. The worker owns
              # the response (cid is just a connection int, any process can
              # http_respond). The Rust gets this for free via axum's per-request
              # tasks; in sw we spawn it explicitly.
              spawn(dial_worker(cid, tx_cfg, db, call_id, to))
          }
      }
  }
}

# dial_worker — runs the blocking Telnyx dial in its own process, links the call
# row to the provider's control id, and writes the HTTP response. Spawned per
# /calls so the acceptor stays responsive (routes.rs:75 trigger_call, but
# off-thread).
fun dial_worker(cid, tx_cfg, db, call_id, to) {
  r = Telnyx.dial(tx_cfg, to)
  case map_get(r, "error") {
    nil ->
      ccid = map_get(r, "call_control_id")
      Db.set_call_control_id(db, call_id, ccid)
      print(f"placed outbound call call_id={call_id} ccid={ccid} to={to}")
      respond_json(cid, 200, json_encode(%{call_control_id: ccid, call_session_id: sval(map_get(r, "call_session_id"))}))
    _ ->
      respond_json(cid, 502, json_encode(%{error: map_get(r, "error")}))
  }
}

# Token check: if no token configured -> open. If configured, require a matching
# `token` field in the JSON body (header-based auth not available; see above).
fun token_ok(token, req) {
  case token {
    "" -> 'true'
    _ ->
      presented = case req { nil -> "" _ -> sval(map_get(req, "token")) }
      case presented == token { 'true' -> 'true' _ -> 'false' }
  }
}

# Build the compliance policy map for evaluate(). Consent is precomputed.
fun build_policy(cfg, db, to, acct) {
  p = map_new()
  # require_consent OFF by default (warm/opt-in); allow_unknown_country OFF.
  p = map_put(p, "require_consent", 'false')
  p = map_put(p, "allow_unknown_country", 'false')
  p = map_put(p, "bypass_calling_hours", bflag(cfg, "bypass_calling_hours"))
  p = map_put(p, "has_consent", Db.has_consent(db, to, acct, iso_now()))
  p
}

fun bflag(cfg, key) {
  v = map_get(cfg, key)
  case v { 'true' -> 'true' _ -> 'false' }
}

# POST /telnyx/webhooks — verify signature, answer inbound calls (routes.rs:165).
# swarmrt delivers no headers, so signature verification can only run in dev
# mode (no public key) here; with a key configured the verify is a documented
# gap (Telnyx.verify_signature returns 'gap' and we fail closed). To still be
# useful for inbound answering in dev, we proceed when no public key is set.
fun handle_webhook(state, cid, body) {
  cfg = map_get(state, "cfg")
  tx_cfg = map_get(state, "tx_cfg")
  public_key = map_get(tx_cfg, "public_key")
  pk = case public_key { nil -> "" _ -> public_key }
  v = Telnyx.verify_signature(pk, "", "", body)
  case v {
    'gap' ->
      print("webhook rejected: signature verification is a swarmrt gap (no headers + no crypto builtin)")
      respond_text(cid, 401, "unauthorized (verify gap)")
    _ ->
      evt = Telnyx.parse_webhook(body)
      print(f"telnyx webhook: {map_get(evt, "event_type")} dir={map_get(evt, "direction")}")
      # Answer is a blocking side-effect; Telnyx only needs a 2xx ack. Respond
      # immediately and offload the answer http_post to a worker so the acceptor
      # never stalls (routes.rs only returns StatusCode::OK).
      case Telnyx.webhook_should_answer(evt) {
        'true' ->
          ccid = map_get(evt, "call_control_id")
          spawn(answer_worker(tx_cfg, ccid))
          'ok'
        _ -> 'ok'
      }
      respond_text(cid, 200, "ok")
  }
}

fun answer_worker(tx_cfg, ccid) {
  Telnyx.answer(tx_cfg, ccid)
  print(f"answered inbound call {ccid}")
}

# GET /api/calls — recent calls as JSON (dashboard read path, dashboard.rs).
fun handle_list_calls(state, cid) {
  db = map_get(state, "db")
  acct = map_get(state, "account_id")
  rows = db_query(db,
    "SELECT id, to_number, from_number, status, disposition, duration_secs, cost_micro_usd, created_at FROM calls WHERE account_id = ? ORDER BY created_at DESC LIMIT 100",
    [acct])
  respond_json(cid, 200, json_encode(rows))
}

# ── response helpers (http_respond) ──────────────────────────────────────────
fun respond_text(cid, status, body) {
  http_respond(cid, status, "Content-Type: text/plain\r\n", body)
}
fun respond_html(cid, status, body) {
  http_respond(cid, status, "Content-Type: text/html; charset=utf-8\r\n", body)
}
fun respond_json(cid, status, body) {
  http_respond(cid, status, "Content-Type: application/json\r\n", body)
}

# Minimal dashboard (the Rust ships a full HTML dashboard; here a lean shell that
# fetches /api/calls — keeps the port focused on the call engine, not UI).
fun dashboard_html() {
  "<!doctype html><html><head><meta charset=utf-8><title>voice-agent</title>"
  ++ "<style>body{font:15px/1.6 -apple-system,system-ui,sans-serif;margin:40px;color:#0f1729}"
  ++ "table{border-collapse:collapse;width:100%}td,th{padding:8px 12px;border-bottom:1px solid #e7e9ee;text-align:left}"
  ++ "h1{font-size:20px}</style></head><body><h1>voice-agent · calls</h1>"
  ++ "<table id=t><thead><tr><th>to</th><th>status</th><th>disp</th><th>dur</th><th>created</th></tr></thead><tbody></tbody></table>"
  ++ "<script>fetch('/api/calls').then(r=>r.json()).then(rows=>{"
  ++ "const tb=document.querySelector('#t tbody');(rows||[]).forEach(c=>{"
  ++ "const tr=document.createElement('tr');tr.innerHTML=`<td>${c.to_number||''}</td><td>${c.status||''}</td>"
  ++ "<td>${c.disposition||''}</td><td>${c.duration_secs||0}s</td><td>${c.created_at||''}</td>`;tb.appendChild(tr);});});"
  ++ "</script></body></html>"
}

# ── small helpers ────────────────────────────────────────────────────────────
fun sval(v) { case v { nil -> "" _ -> v } }

# epoch-ms marker as the timestamp string (the calendar/timezone GAP — see
# Recorder.iso_now and Compliance). Ordering-correct; not human RFC3339.
fun iso_now() { f"@{timestamp()}ms" }

# crude unique-ish id (no uuid builtin): epoch-ms. Good enough for the call-row
# primary key in a single instance (one acceptor process serializes inserts, so
# even same-ms collisions are vanishingly unlikely). Production wants a real
# uuid v4 — a swarmrt gap, documented in the runbook.
fun gen_id() { f"call-{timestamp()}" }

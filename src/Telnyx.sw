# Telnyx.sw — Telnyx side of the voice agent, ported from
# /tmp/va-src/src/telnyx/* and src/telephony/telnyx.rs.
#
# Two halves, mirroring the Rust telephony split:
#   * Call Control (REST)  : dial / answer / transfer / hangup  → http_post
#   * Media protocol (WS)  : parse inbound frames → neutral MediaEvent,
#                            build outbound media / clear frames.
#
# Media-frame BUILDING (telnyx_media / telnyx_clear / telnyx_mark) and
# frame INSPECTION (telnyx_event / frame_field) already live in lib/Voice.sw
# (auto-imported from <swarmrt-root>/lib). This module adds the REST control
# plane and the neutral MediaEvent mapping that Voice.sw does not cover, plus
# an honest Ed25519 webhook-verification stub (swarmrt crypto gap).
#
# Wire contract source of truth: the Rust dial_body/answer_body/streaming_params
# in client.rs and the Inbound enum in events.rs.

module Telnyx

import Voice

export [
    # Call Control REST
    dial, answer, transfer, hangup,
    dial_body, answer_body, streaming_params,
    # Media protocol (neutral mapping)
    parse_inbound, media_track,
    # Webhook
    parse_webhook, webhook_should_answer, verify_signature,
    # config helper
    telnyx_config
]

# NOTE: this is a fun, not a top-level `const`. A top-level `const` in an
# IMPORTED module makes swc drop every cross-module forward declaration for
# that module (Baz_greet undeclared), so an importable lib must avoid module
# consts. swarmrt gap — documented in the runbook.
fun api_base() { "https://api.telnyx.com" }

# ============================================================
# Config — mirrors Rust TelnyxConfig (config.rs:77). A plain map.
#   keys: api_key, connection_id, from_number, stream_url,
#         webhook_url, public_key (public_key "" = skip verify, dev only)
# ============================================================
fun telnyx_config() {
    c = map_put(map_new(),  "api_key",       getenv("TELNYX_API_KEY"))
    c = map_put(c, "connection_id", getenv("TELNYX_CONNECTION_ID"))
    c = map_put(c, "from_number",   getenv("TELNYX_FROM_NUMBER"))
    c = map_put(c, "stream_url",    getenv("TELNYX_STREAM_URL"))
    c = map_put(c, "webhook_url",   getenv("TELNYX_WEBHOOK_URL"))
    map_put(c, "public_key",  getenv("TELNYX_PUBLIC_KEY"))
}

# ============================================================
# Bidirectional media-streaming params shared by dial + answer
# (Rust streaming_params, client.rs:42). Centralised because the
# streaming contract is the most volatile part of the wire.
#   stream_track = inbound_track  -> caller audio ONLY (NOT both_tracks,
#     which would echo the agent's own audio back as "caller" speech and
#     cause constant self-interruption — see client.rs:46 comment).
#   bidirectional rtp + PCMU      -> low-latency µ-law playback path.
# ============================================================
fun streaming_params(cfg) {
    p = map_put(map_new(),  "stream_url", map_get(cfg, "stream_url"))
    p = map_put(p, "stream_track", "inbound_track")
    p = map_put(p, "stream_bidirectional_mode", "rtp")
    map_put(p, "stream_bidirectional_codec", "PCMU")
}

# POST /v2/calls (dial) body (Rust dial_body, client.rs:56).
# Routing fields + merged streaming params.
fun dial_body(cfg, to) {
    b = map_put(map_new(),  "connection_id", map_get(cfg, "connection_id"))
    b = map_put(b, "to", to)
    b = map_put(b, "from", map_get(cfg, "from_number"))
    b = map_put(b, "webhook_url", map_get(cfg, "webhook_url"))
    merge(b, streaming_params(cfg))
}

# answer action body = streaming params ONLY (Rust answer_body, client.rs:68).
# No routing fields on the answer action.
fun answer_body(cfg) {
    streaming_params(cfg)
}

# shallow-merge object `extra` into `target` (Rust merge, client.rs:73).
fun merge(target, extra) {
    fold(fun(acc, k) { map_put(acc, k, map_get(extra, k)) },
         target, map_keys(extra))
}

# ============================================================
# Call Control REST actions — all map to http_post with bearer auth.
# Rust returns typed errors on non-2xx; swarmrt http_post returns the
# response BODY string (or nil on transport failure) with NO status code,
# so we treat nil as failure and otherwise json_decode the body. The
# Telnyx success envelope is {"data": {...}} ; an error body has {"errors":...}.
# (swarmrt gap: http_post hides the HTTP status — documented in runbook.)
# ============================================================

fun auth_headers(cfg) {
    [f"Authorization: Bearer {map_get(cfg, "api_key")}",
     "Content-Type: application/json"]
}

# dial(cfg, to) -> map {call_control_id, call_session_id} | {error: ...}
# Rust TelnyxClient::dial (client.rs:91) + adapter (telephony/telnyx.rs:38).
fun dial(cfg, to) {
    url  = f"{api_base()}/v2/calls"
    resp = http_post(url, auth_headers(cfg), json_encode(dial_body(cfg, to)))
    case resp {
        'nil' -> map_put(map_new(), "error", "dial transport failure")
        _ ->
            data = map_get(json_decode(resp), "data")
            case data {
                'nil' -> map_put(map_new(), "error", f"dial failed: {resp}")
                _ ->
                    r = map_put(map_new(),  "call_control_id", map_get(data, "call_control_id"))
                    r = map_put(r, "call_leg_id",     map_get(data, "call_leg_id"))
                    map_put(r, "call_session_id", map_get(data, "call_session_id"))
            }
    }
}

# answer(cfg, ccid) -> 'ok' | {error} — inbound mirror of dial (client.rs:113).
fun answer(cfg, ccid) {
    url = f"{api_base()}/v2/calls/{ccid}/actions/answer"
    action_post(cfg, url, json_encode(answer_body(cfg)), "answer")
}

# transfer(cfg, ccid, to, from) -> 'ok' | {error} — warm transfer (client.rs:131).
fun transfer(cfg, ccid, to, from) {
    url  = f"{api_base()}/v2/calls/{ccid}/actions/transfer"
    body = map_put(map_put(map_new(), "to", to), "from", from)
    action_post(cfg, url, json_encode(body), "transfer")
}

# hangup(cfg, ccid) -> 'ok' | {error} — end the call (client.rs:147).
fun hangup(cfg, ccid) {
    url = f"{api_base()}/v2/calls/{ccid}/actions/hangup"
    action_post(cfg, url, "{}", "hangup")
}

# action POST: any non-nil body that decodes to a data envelope is success.
fun action_post(cfg, url, body, name) {
    resp = http_post(url, auth_headers(cfg), body)
    case resp {
        'nil' -> map_put(map_new(), "error", f"{name} transport failure")
        _ ->
            case map_get(json_decode(resp), "data") {
                'nil' -> map_put(map_new(), "error", f"{name} failed: {resp}")
                _ -> 'ok'
            }
    }
}

# ============================================================
# Media protocol — neutral inbound mapping (Rust TelnyxMedia::parse_inbound,
# telephony/telnyx.rs:66; Inbound enum, events.rs:13).
#
# parse_inbound(text) -> a tagged map the bridge case-dispatches on:
#   {kind:"start",  call_control_id, stream_id, from, to}
#   {kind:"audio",  payload (b64), is_outbound}   is_outbound = echo of our
#                                                  own track → never re-feed.
#   {kind:"stop"}
#   {kind:"ignored"}                               connected/dtmf/mark/bad json
# A malformed frame is NEVER an error — it maps to ignored (telnyx.rs:77).
# ============================================================
fun parse_inbound(text) {
    case Voice.telnyx_event(text) {
        "start"  -> parse_start(text)
        "media"  -> parse_media(text)
        "stop"   -> map_put(map_new(), "kind", "stop")
        _        -> map_put(map_new(), "kind", "ignored")
    }
}

fun parse_start(text) {
    f = json_decode(text)
    start = map_get(f, "start")
    case start {
        'nil' -> map_put(map_new(), "kind", "ignored")
        _ ->
            m = map_put(map_new(),  "kind", "start")
            m = map_put(m, "call_control_id", sval(map_get(start, "call_control_id")))
            m = map_put(m, "from", sval(map_get(start, "from")))
            m = map_put(m, "to",   sval(map_get(start, "to")))
            map_put(m, "stream_id", sval(map_get(f, "stream_id")))
    }
}

fun parse_media(text) {
    f = json_decode(text)
    media = map_get(f, "media")
    case media {
        'nil' -> map_put(map_new(), "kind", "ignored")
        _ ->
            track = sval(map_get(media, "track"))
            m = map_put(map_new(),  "kind", "audio")
            m = map_put(m, "payload", sval(map_get(media, "payload")))
            map_put(m, "is_outbound", track == "outbound")
    }
}

# media_track(text) -> "inbound" | "outbound" | "" (echo-suppression helper).
fun media_track(text) {
    f = json_decode(text)
    m = map_get(f, "media")
    case m { 'nil' -> "" _ -> sval(map_get(m, "track")) }
}

# ============================================================
# Webhook — event parse + inbound-answer decision + signature verify.
# (Rust webhook.rs + http/routes.rs::telnyx_webhook.)
# ============================================================

# parse_webhook(body) -> {event_type, call_control_id, from, to,
#                         hangup_cause, direction}  (webhook.rs:19 shape).
fun parse_webhook(body) {
    data = map_get(json_decode(body), "data")
    case data {
        'nil' -> map_put(map_new(), "event_type", "")
        _ ->
            p = map_get(data, "payload")
            pl = case p { 'nil' -> map_new() _ -> p }
            m = map_put(map_new(),  "event_type", sval(map_get(data, "event_type")))
            m = map_put(m, "call_control_id", sval(map_get(pl, "call_control_id")))
            m = map_put(m, "from", sval(map_get(pl, "from")))
            m = map_put(m, "to",   sval(map_get(pl, "to")))
            m = map_put(m, "hangup_cause", sval(map_get(pl, "hangup_cause")))
            map_put(m, "direction", sval(map_get(pl, "direction")))
    }
}

# webhook_should_answer(evt) -> 'true' when this is an INBOUND new call we must
# answer. Outbound legs also emit call.initiated (direction "outgoing") — those
# are ignored; their streaming was configured in the dial command already.
# (routes.rs:206 logic.)
fun webhook_should_answer(evt) {
    (map_get(evt, "event_type") == "call.initiated") &&
    (map_get(evt, "direction") == "incoming")
}

# ------------------------------------------------------------
# verify_signature — Telnyx signs every webhook Ed25519 over the bytes
# "{timestamp}|{raw_body}", base64 sig in `telnyx-signature-ed25519` and
# `telnyx-timestamp` headers (webhook.rs:50).
#
# >>> swarmrt GAP: no Ed25519 / SHA-512 / curve25519 builtin exists. <<<
# Options (see runbook):
#   1. openssl-builtin in swarmrt  (NOT present; would be the production fix)
#   2. pure-sw Ed25519             (needs bignum + SHA-512; infeasible today —
#                                    sw has no big-integer or bitwise ops)
#   3. shell out to `openssl pkeyutl -verify` (sandboxed-shell builtin exists)
#   4. honest stub (this default): when public_key == "" skip verify exactly
#      like Rust dev mode; when set, return 'gap' so the caller fails closed
#      (rejects the webhook) rather than silently trusting it.
#
# verify_signature(public_key_b64, sig_b64, timestamp, body)
#   -> 'ok'   (verification skipped: dev mode, public_key == "")
#   -> 'gap'  (key configured but swarmrt cannot verify — fail closed)
# ------------------------------------------------------------
fun verify_signature(public_key_b64, sig_b64, timestamp, body) {
    case public_key_b64 {
        ""  -> 'ok'
        'nil' -> 'ok'
        _   -> 'gap'
    }
}

# ============================================================
# small helpers
# ============================================================

# sval(v): nil -> "", else v   (mirror Rust Option<String> -> "").
fun sval(v) { if (v == nil) { "" } else { v } }

# fold(f, acc, list) — left fold used by merge.
fun fold(f, acc, list) {
    case list {
        [] -> acc
        [h | t] -> fold(f, f(acc, h), t)
    }
}

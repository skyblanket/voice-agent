# test_telnyx.sw — structural/loopback tests for the Telnyx port.
# No network: exercises the pure body builders, the neutral inbound parser,
# the webhook decision, and the Ed25519 verify stub. Run:
#   swc build src/test_telnyx.sw -o /tmp/test_telnyx && /tmp/test_telnyx

module TestTelnyx

import Telnyx
import Voice

fun cfg() {
    c = map_put(map_new(),  "api_key", "KEYxxx")
    c = map_put(c, "connection_id", "conn-123")
    c = map_put(c, "from_number", "+13125550000")
    c = map_put(c, "stream_url", "wss://host.example/telnyx/media")
    c = map_put(c, "webhook_url", "https://host.example/telnyx/webhooks")
    map_put(c, "public_key", "")
}

fun check(name, got, want) {
    if (got == want) {
        print(f"PASS {name}")
    } else {
        print(f"FAIL {name}: got={got} want={want}")
    }
}

fun main() {
    c = cfg()

    # --- dial_body: routing + merged streaming params (client.rs:189 test) ---
    db = Telnyx.dial_body(c, "+13125551234")
    check("dial.connection_id", map_get(db, "connection_id"), "conn-123")
    check("dial.to",            map_get(db, "to"), "+13125551234")
    check("dial.from",          map_get(db, "from"), "+13125550000")
    check("dial.webhook_url",   map_get(db, "webhook_url"), "https://host.example/telnyx/webhooks")
    check("dial.stream_url",    map_get(db, "stream_url"), "wss://host.example/telnyx/media")
    check("dial.stream_track",  map_get(db, "stream_track"), "inbound_track")
    check("dial.bidir_mode",    map_get(db, "stream_bidirectional_mode"), "rtp")
    check("dial.bidir_codec",   map_get(db, "stream_bidirectional_codec"), "PCMU")

    # --- answer_body: streaming params ONLY, no routing (client.rs:203 test) ---
    ab = Telnyx.answer_body(c)
    check("answer.stream_url",  map_get(ab, "stream_url"), "wss://host.example/telnyx/media")
    check("answer.bidir_mode",  map_get(ab, "stream_bidirectional_mode"), "rtp")
    check("answer.no_conn",     map_get(ab, "connection_id"), nil)
    check("answer.no_to",       map_get(ab, "to"), nil)

    # --- parse_inbound: start (events.rs:79 test) ---
    start_json = "{\"event\":\"start\",\"sequence_number\":\"1\",\"start\":{\"call_control_id\":\"v2:abc\",\"from\":\"+13122010094\",\"to\":\"+13122123456\",\"media_format\":{\"encoding\":\"PCMU\",\"sample_rate\":8000,\"channels\":1}},\"stream_id\":\"STREAM-1\"}"
    s = Telnyx.parse_inbound(start_json)
    check("start.kind",   map_get(s, "kind"), "start")
    check("start.ccid",   map_get(s, "call_control_id"), "v2:abc")
    check("start.stream", map_get(s, "stream_id"), "STREAM-1")
    check("start.from",   map_get(s, "from"), "+13122010094")

    # --- parse_inbound: inbound media is NOT outbound (telnyx.rs:105 test) ---
    media_in = "{\"event\":\"media\",\"sequence_number\":\"4\",\"media\":{\"track\":\"inbound\",\"chunk\":\"2\",\"timestamp\":\"5\",\"payload\":\"AAAA\"},\"stream_id\":\"STREAM-1\"}"
    mi = Telnyx.parse_inbound(media_in)
    check("media_in.kind",     map_get(mi, "kind"), "audio")
    check("media_in.payload",  map_get(mi, "payload"), "AAAA")
    check("media_in.outbound", map_get(mi, "is_outbound"), 'false')

    # --- parse_inbound: outbound track flagged for echo suppression (telnyx.rs:120) ---
    media_out = "{\"event\":\"media\",\"media\":{\"track\":\"outbound\",\"payload\":\"BBBB\"}}"
    mo = Telnyx.parse_inbound(media_out)
    check("media_out.outbound", map_get(mo, "is_outbound"), 'true')

    # --- parse_inbound: stop, unknown, malformed (events.rs:113, telnyx.rs:129) ---
    check("stop.kind",    map_get(Telnyx.parse_inbound("{\"event\":\"stop\"}"), "kind"), "stop")
    check("dtmf.ignored", map_get(Telnyx.parse_inbound("{\"event\":\"dtmf\",\"dtmf\":{\"digit\":\"1\"}}"), "kind"), "ignored")
    check("bad.ignored",  map_get(Telnyx.parse_inbound("not json"), "kind"), "ignored")

    # --- outbound frame builders (Voice.sw) round-trip through parse ---
    frame = Voice.telnyx_media("ZZZZ")
    rt = Telnyx.parse_inbound(frame)
    check("rt.payload", map_get(rt, "payload"), "ZZZZ")
    check("clear.event", Voice.frame_field(Voice.telnyx_clear(), "event"), "clear")

    # --- webhook parse + inbound-answer decision (webhook.rs:113, routes.rs:206) ---
    wh_in = "{\"data\":{\"event_type\":\"call.initiated\",\"payload\":{\"call_control_id\":\"v2:in\",\"direction\":\"incoming\"}}}"
    ei = Telnyx.parse_webhook(wh_in)
    check("wh.event_type", map_get(ei, "event_type"), "call.initiated")
    check("wh.ccid",       map_get(ei, "call_control_id"), "v2:in")
    check("wh.direction",  map_get(ei, "direction"), "incoming")
    check("wh.should_answer_in", Telnyx.webhook_should_answer(ei), 'true')

    wh_out = "{\"data\":{\"event_type\":\"call.initiated\",\"payload\":{\"call_control_id\":\"v2:out\",\"direction\":\"outgoing\"}}}"
    eo = Telnyx.parse_webhook(wh_out)
    check("wh.should_answer_out", Telnyx.webhook_should_answer(eo), 'false')

    wh_ans = "{\"data\":{\"event_type\":\"call.answered\",\"payload\":{\"call_control_id\":\"v2:abc\",\"from\":\"+1\",\"to\":\"+2\"}}}"
    ea = Telnyx.parse_webhook(wh_ans)
    check("wh.answered_dir_empty", map_get(ea, "direction"), "")
    check("wh.should_answer_ans",  Telnyx.webhook_should_answer(ea), 'false')

    # --- verify_signature stub: dev mode skip vs configured-key gap ---
    check("verify.dev_skip",  Telnyx.verify_signature("", "sig", "1700000000", "body"), 'ok')
    check("verify.gap_closed", Telnyx.verify_signature("Zm9v", "sig", "1700000000", "body"), 'gap')

    print("--- done ---")
}

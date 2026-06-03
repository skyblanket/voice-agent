# voice-agent (sw / swarmrt) — runbook + port notes

A faithful, idiomatic port of the Rust `snekghetti/voice-agent` (low-latency
outbound AI voice agent: Telnyx Call Control + Telnyx Media Streaming WS <->
OpenAI Realtime, native speech-to-speech) onto **swarmrt** + the **sw** language.

Built as its own project at `/Users/sky/voice-agent`, consuming swarmrt the way
swarm-code does — it does NOT modify the swarmrt repo. The voice substrate
(`lib/Voice.sw`, `wsc_connect_tls`, `wsc_set_handler`, the WS server,
`swarmrt_audio.h` codecs, `db_*`, `http_post`) is reused as-is.

This document covers MAP 3 (the bridge + agent + everything else). The Telnyx
control/media half (`src/Telnyx.sw`, `src/test_telnyx.sw`) is owned by MAP 2 and
consumed here through its public functions.

---

## The one-sentence architecture

> Telnyx dials the callee, opens a Media Streaming WebSocket to our **sw WS
> server**; on the `start` frame the acceptor **spawns one supervised sw process
> per call**, which opens its **own** OpenAI Realtime WS client and bridges the
> two streams with a **single selective-receive loop** — caller audio in as
> `{'ws_message'}`, model audio/events in as `{'wsc_message'}` — doing µ-law
> passthrough (zero transcode), server-VAD barge-in, and function-tool dispatch.

This is the cleanest possible mapping of the Rust's per-call bridge onto the
actor runtime. See "The bridge mapping" below.

---

## Module breakdown (sw)

| Module | Ports (Rust) | Responsibility |
|---|---|---|
| `src/Config.sw` | `config.rs` | env -> one immutable config map (`getenv`, fail-fast required vars, defaults). |
| `src/Persona.sw` | `agent/persona.rs`, `agent/mod.rs` | the logistics "Maya" system prompt as ordered sections rendered to Markdown. |
| `src/Tools.sw` | `openai/tools.rs` | the 4 function-tool JSON schemas + `dispatch(name,args,handoff)` -> `{output, action}`. |
| `src/Compliance.sw` | `compliance/mod.rs` | the pre-call gate: DNC, calling-hours (pure tz math), consent, multi-reason. |
| `src/Db.sw` | `db/mod.rs`, `db/records.rs`, `db/schema.sql` | SQLite schema + queries (`db_*`), parameterized. |
| `src/Recorder.sw` | `db/records.rs` `CallRecorder` | a per-call stateful **process** for fire-and-forget transcript/event/finalize writes. |
| `src/Bridge.sw` | `bridge.rs`, `openai/events.rs`, `openai/realtime.rs`, `audio/*` | **THE CORE**: one process per call, the selective-receive pump, barge-in, tool dispatch, audio edges. |
| `src/Server.sw` | `app.rs`, `http/routes.rs`, `telnyx/media.rs` | HTTP+WS acceptor: `/telnyx/media` hand-off, `POST /calls` (compliance+dial), webhooks, dashboard. |
| `src/Main.sw` | `main.rs` | CLI (serve / call / preflight) selected by `VA_MODE` (no argv builtin). |
| `src/Telnyx.sw` | `telnyx/*`, `telephony/telnyx.rs` | (MAP 2) Call Control REST + media-frame parse + webhook. |
| `src/test_voice_agent.sw` | the Rust `#[cfg(test)]` suites | 57 structural/loopback assertions. |

Frame builders/parsers (`telnyx_media`, `telnyx_clear`, `realtime_append`,
`realtime_cancel`, `realtime_create_response`, `openai_type`, `frame_field`)
come from swarmrt's `lib/Voice.sw` — auto-imported, no copy.

---

## The bridge mapping (the heart of the port)

The Rust `bridge.rs` topology, per call:
- a **carrier writer** task owning the Telnyx sink, fed by a bounded mpsc channel
- a **carrier reader** task: caller audio -> OpenAI input buffer
- a **supervised OpenAI side**: configure session, greet, pump events, reconnect
- a `tokio::select!` that ends on first of: carrier end / openai end / max-duration / idle

In sw this collapses to **one process** (`Bridge.bridge/1`) with a single
`receive`:

```
receive {
  {'ws_message', conn, text}  -> handle_telnyx(...)   # caller audio + control
  {'ws_close', _}             -> end_call(...)
  {'wsc_message', oa, text}   -> handle_openai(...)    # model audio + events
  {'wsc_close', _}            -> end_call(...)
  {'greet_now'}               -> maybe_greet(...)      # greeting fallback timer
  after IDLE_MS { ... idle watchdog / max-duration check ... }
}
```

How each Rust property maps:

- **One writer per socket** — the call process is the *only* writer of both
  sockets (`ws_send(conn,...)` to Telnyx, `wsc_send(oa,...)` to OpenAI). No mutex
  around a sink, no channel: the **mailbox serializes** every write.
- **Bounded channels / backpressure** — the actor mailbox *is* the queue. The
  runtime blocks the process between frames, so there's no busy-poll and **no
  added latency** on the outbound (OpenAI->Telnyx) leg.
- **Barge-in** — on `input_audio_buffer.speech_started` the bridge sends a Telnyx
  `clear` to flush queued agent audio; server-VAD cancels the in-flight response,
  so there is no explicit `response.cancel` (matches the Rust). Records `barge_in_clear`.
- **Greeting gate** — greet exactly once: on `session.updated`, OR after a 2 s
  fallback fired by a tiny timer process that sends `{'greet_now'}` (bridge.rs:360,
  :579 → `maybe_greet` + `greet_timer`). A `greeted` flag dedupes.
- **Guards** — max-duration is checked at the top of each loop turn against the
  call-start `timestamp()`; idle is the `after IDLE_MS` arm. Either ends the call
  and hangs up the PSTN leg (bridge.rs:141-146, :592).
- **Echo suppression** — inbound frames tagged `track:"outbound"` are dropped,
  never re-fed to the model (bridge.rs:214). (Belt-and-suspenders with the dial's
  `stream_track: inbound_track`.)
- **Per-call isolation / supervision** — the acceptor is supervised
  `one_for_one`; each call runs in its own process, so a crash in one call kills
  only that call. (See "Known simplification: reconnect" below.)

### Tool dispatch (the 4 functions)

`response.done` carries completed function calls. `Bridge.function_calls/1`
pulls every `output` item of `type:"function_call"`, then for each:
1. `Tools.dispatch(name, args, handoff_number)` -> `{output_json, action}`
2. return the result to the model via `conversation.item.create`
   (`function_call_output`) so conversation state stays consistent
3. perform the telephony side-effect from `action`:
   - `{'continue'}` -> `response.create` (let the model narrate the result)
   - `{'hangup', opt_out}` -> if opt_out, add callee to DNC; sleep 1.5 s grace so
     the goodbye flushes; `Telnyx.hangup`; end the call
   - `{'transfer', to}` -> `Telnyx.transfer` (warm hand-off to a human)

This is exactly bridge.rs `handle_tool_call` (`:467`), with `case` dispatch in
place of the Rust `match`.

### Audio (µ-law passthrough vs PCM16)

- **pcmu (default, the hot path):** OpenAI is configured with the GA format
  object `{"type":"audio/pcmu"}` on both legs, so the base64 µ-law payload is
  shuttled **byte-for-byte** — zero decode, resample, or re-encode. In sw this is
  literally `b64` in, `b64` out: the model audio leg never touches raw bytes
  (`Bridge.telnyx_to_openai`/`openai_to_telnyx` are the identity for pcmu).
- **pcm16 (optional, higher fidelity):** `Voice.ulaw_to_pcm16` + `Voice.resample`
  8k->24k inbound, and the reverse outbound, backed by `swarmrt_audio.h`
  (`audio_ulaw_to_pcm16` / `audio_pcm16_to_ulaw` / `audio_resample`, base64
  in/out). Set `AUDIO_WIRE_FORMAT=pcm16`.

---

## Compliance — the timezone story (swarmrt GAP, handled in pure sw)

The Rust calling-hours check uses `chrono`:
`Utc::now().with_timezone(FixedOffset).hour()`. **swarmrt has no calendar /
timezone builtin — only `timestamp()` (ms since the Unix epoch).**

It turns out a calendar is NOT needed for this check, and `Compliance.sw`
implements it entirely in sw with zero runtime change:

- hour-of-day in UTC is a pure function of the epoch second:
  `(epoch_secs / 3600) mod 24`
- a fixed UTC offset (minutes) shifts it linearly:
  `local_hour = floormod((epoch_secs/60 + offset_min), 1440) / 60`
- the window check is "inside `[start,end)` in **every** representative zone the
  country spans" — US Eastern..Pacific, India IST — exactly the Rust's
  conservative stance (`compliance/mod.rs:309`).

DST is deliberately ignored — **so does the Rust** (mod.rs:86, "DST ignored —
erring toward the tighter window"), so we are at full behavioral parity. The
tests reproduce the Rust's exact UTC instants (2026-06-02, days-since-epoch
20606) and pass: India 07:30 IST deny / 14:30 IST allow / 21:30 IST deny; US
allow-all-zones / Pacific-too-early deny / Eastern-too-late deny.

**Where a real time library WOULD matter (future):** DST-correct windows or
per-area-code (NPA→tz) precision — both of which the Rust also punts on. A native
`now_utc_parts()` / tz builtin in swarmrt would let us tighten this; not required
for parity today.

---

## GA wire contract (done — matches the Rust source exactly)

The OpenAI leg speaks the **GA `gpt-realtime`** Realtime contract, identical to
the Rust `openai/events.rs` + `openai/realtime.rs` + `audio/mod.rs`:

- **`session.update` is GA-nested** (`Bridge.session_update_full`): `session.type
  = "realtime"`, `output_modalities:["audio"]`, `audio.input.{format,
  transcription{model,language[,delay]}, turn_detection}`,
  `audio.output.{format, voice}`, top-level `instructions` / `tools` (the 4) /
  `tool_choice:"auto"`. Optional `reasoning.effort` and `max_output_tokens` are
  **omitted unless set** (events.rs:81-87 — `mini` rejects an unknown `reasoning`
  key). The whisper `delay` knob is included only for `*whisper*` transcribers
  (events.rs:73). Verified by `t_session_update` + `t_session_optional_keys`.
- **Format is the GA object**, not the old beta token: `{"type":"audio/pcmu"}`
  (pcmu) / `{"type":"audio/pcm","rate":24000}` (pcm16) — `Config.load`.
- **Connect uses GA headers** (`Bridge.ga_connect`): `Authorization: Bearer` +
  optional `openai-safety-identifier`, and crucially **no `OpenAI-Beta` header**
  (realtime.rs:21). The model is pinned via `?model=`.
- **Inbound audio** matches `response.output_audio.delta` (events.rs:31).

**swarmrt-Voice gap (why the port doesn't use `Voice.realtime_connect`):**
`lib/Voice.sw:53-60`'s `realtime_connect` unconditionally injects
`OpenAI-Beta: realtime=v1`, and `Voice.session_update` (`:74-88`) builds the
beta-flat `input_audio_format`/`output_audio_format` shape. Both are the beta
wire. Since the swarmrt repo is off-limits to this project, the port builds the
GA connection + GA session itself (`Bridge.ga_connect` calls the
`wsc_connect_tls(url, headers)` builtin directly with the GA header set, and
`Bridge.session_update_full` builds the nested session JSON). **Upstream fix for
swarmrt: make `Voice.realtime_connect`'s beta header opt-out-able (e.g. `beta:
nil` => omit) and add a GA `session_update` variant** so a Voice-based agent can
target `gpt-realtime` without rebuilding the session by hand.

---

## Other swarmrt gaps for production voice

| Gap | Impact | How handled here |
|---|---|---|
| **Ed25519 webhook verify** (no crypto builtin: no ed25519/sha512/sign/verify) | Telnyx signs webhooks; can't verify in-process. | `Telnyx.verify_signature` (MAP 2): dev-mode skip when no public key (matches Rust routes.rs:170); when a key is set it returns `'gap'` and the server **fails closed** (rejects the webhook) rather than trusting an unauthenticated request that can place calls. **Production fix: a native `ed25519_verify` builtin in swarmrt**, or an out-of-process `openssl pkeyutl -verify` shell (sketched, but `shell`/`file_*` exist so it's feasible). |
| **`Voice.sw` is on the beta Realtime wire** (`realtime_connect` hardcodes `OpenAI-Beta`; `session_update` is beta-flat) | A `Voice`-based agent can't target GA `gpt-realtime` as-is. | The port bypasses both: `Bridge.ga_connect` + `Bridge.session_update_full` build the GA connection/session directly (see the GA section above). **Upstream fix: opt-out-able beta header + a GA session_update in `Voice.sw`.** |
| **No HTTP request headers** (`http_request` delivers `headers=""`) | Can't read `Authorization` on `POST /calls` or the Telnyx signature headers. | `/calls` bearer auth falls back to a `token` field in the JSON body when `API_AUTH_TOKEN` is set (stopgap, documented). Webhook verify can only run in dev mode. **Production fix: have the C HTTP layer pass parsed headers in the `http_request` tuple.** |
| **No HTTP status from `http_post`** | Telnyx REST errors look like a body, not a status code. | `Telnyx.dial/answer/transfer/hangup` treat a `{"data":...}` envelope as success and anything else as an error (MAP 2). **Production fix: `http_post` returning `{status, body}`.** |
| **No argv builtin** | Can't do `voice-agent serve` / `call --to`. | Subcommand via `VA_MODE` env (`serve`/`call`/`preflight`), target via `VA_TO`. |
| **No uuid builtin** | Call-row primary key. | `gen_id()` = `call-<epoch_ms>` (one acceptor serializes inserts). **Production fix: a uuid v4 builtin.** |
| **No RFC3339 / calendar** | `at`/`created_at`/`ended_at` strings. | Stored as `@<epoch_ms>ms` markers — ordering-correct (all the columns are used for), not human-readable. Same root cause as the timezone gap. |
| **WAL not checkpointed on hard kill** | A row inserted milliseconds before SIGKILL may sit in the `-wal`. | Not a code issue (normal SQLite WAL); a clean shutdown checkpoints. |
| **In-VM blocking WS connect deadlocks while a server WS conn is live** (FOUND during the loopback) | `wsc_connect`/`wsc_connect_tls` do a *blocking* `connect()` + handshake `recv()` on a scheduler thread (`swarmrt_builtins_studio.h:6442,6485`). If the WS server you're serving AND the WS server you're dialing both live in the **same VM**, the dial deadlocks against the in-VM accept/handshake servicing. Isolated to one line: *while any incoming WS server connection is live, an in-VM `wsc_connect_tls` never returns* (repro: a fully-independent connector hangs purely because a server conn is open). | **Not a bridge bug and not a production issue** — in production OpenAI is *remote*, so the dial's handshake `recv()` returns over the network normally (proven: a standalone `wsc_connect_tls` to a lightly-loaded local server returns `handle=0` fine). It only bites the *test harness*, so the loopback runs the OpenAI stand-in (`oa_mock`) as a **separate OS process** (its own VM). **Production fix for full in-VM self-test: a non-blocking `wsc_connect` that yields the scheduler thread during connect/handshake** (the HTTP *server* side is already event-driven via `sw_receive_any`; the client side is the asymmetry). |

### Blocking REST calls must be offloaded (found + fixed during the port)

swarmrt's `http_post` is **synchronous and blocking**. The acceptor is a *single*
process handling both HTTP and WS, so doing the Telnyx dial (`POST /calls`) or
the inbound answer (webhook) *inline* in the acceptor stalls **every** other
request until that REST round trip returns. (The Rust gets concurrency for free —
axum runs each request in its own task.)

Fix in this port: `POST /calls` spawns a `dial_worker` process and the webhook
spawns an `answer_worker`; each owns its own `http_respond`/side-effect (the
connection id is just an int, so any process can respond). Verified live: while a
dial to `api.telnyx.com` was in flight, `/health` and `/api/calls` stayed
responsive, and the dial returned a real Telnyx `10009 Authentication failed`
mapped to a `502`. The per-call bridge already performs its hangup/transfer from
the per-call process, so those were never on the acceptor's critical path.

### Known simplification: mid-call OpenAI reconnect

The Rust supervises the OpenAI socket and **reconnects with backoff** if it drops
mid-call (bridge.rs:299). This port **ends the call on `{'wsc_close'}`** instead.
Reason: a correct reconnect must re-send `session.update` AND re-buffer the
in-flight audio that was queued during the gap, which needs a small outbound ring
buffer that the actor-mailbox model doesn't give for free. The cleaner sw shape
is to let the call **crash and be reborn by its supervisor**, but that loses the
live RTP leg, so we currently end gracefully. This is the one place the port is
behaviorally narrower than the Rust; flagged here as the top follow-up.

---

## Build

```bash
cd /Users/sky/voice-agent
SW_QUIET=1 /Users/sky/swarmrt/bin/swc build src/Main.sw -o bin/voice-agent

# tests (57 structural/loopback assertions — no network)
SW_QUIET=1 /Users/sky/swarmrt/bin/swc build src/test_voice_agent.sw -o bin/test
./bin/test
```

A **live call** additionally needs a TLS-enabled swc for the OpenAI `wss` client
leg:

```bash
cd /Users/sky/swarmrt && make SWARMRT_TLS=1 swc libswarmrt   # macOS; on Linux TLS is on by default
```

(without `SWARMRT_TLS=1`, `wsc_connect_tls` to `wss://` refuses — `ws://` still
works for a local mock.)

---

## Run

### Server (serve mode — default)

```bash
OPENAI_API_KEY=sk-...                 \
TELNYX_API_KEY=KEY...                  \
TELNYX_CONNECTION_ID=...               \
TELNYX_FROM_NUMBER=+1312...            \
TELNYX_STREAM_URL=wss://you/telnyx/media     \
TELNYX_WEBHOOK_URL=https://you/telnyx/webhooks \
TELNYX_PUBLIC_KEY=...                  \  # base64 Ed25519; omit for dev (skips verify)
BIND_PORT=8080                         \
./bin/voice-agent
```

Routes:
- `GET  /health` -> `ok`
- `GET  /` -> minimal call dashboard; `GET /api/calls` -> recent calls JSON
- `POST /calls` `{"to":"+1312..."}` -> compliance gate, then Telnyx dial. Blocked
  calls return `403` with the reason codes and are recorded (`status=blocked`).
- `POST /telnyx/webhooks` -> verify + answer inbound calls
- `WS   /telnyx/media` -> Telnyx Media Streaming; spawns the per-call bridge

Telnyx must reach your `TELNYX_STREAM_URL` (wss) and `TELNYX_WEBHOOK_URL` (https),
so put this behind a TLS terminator / tunnel.

### Place one call (call mode)

```bash
VA_MODE=call VA_TO=+13125551234 OPENAI_API_KEY=... TELNYX_*=... ./bin/voice-agent
```

### Preflight the OpenAI leg only (preflight mode)

Opens a real Realtime session, sends `session.update`, waits for
`session.updated`. No telephony, no phone charge. **Needs the TLS swc build.**

```bash
VA_MODE=preflight OPENAI_API_KEY=sk-... ./bin/voice-agent
```

---

## Config (env)

| Var | Default | Notes |
|---|---|---|
| `OPENAI_API_KEY` | **required** | Realtime auth. |
| `OPENAI_REALTIME_URL` | `wss://api.openai.com/v1/realtime` | |
| `OPENAI_REALTIME_MODEL` | `gpt-realtime-mini` | |
| `OPENAI_VOICE` | `marin` | |
| `OPENAI_TRANSCRIBE_MODEL` | `gpt-realtime-whisper` | caller-speech transcript for the record. |
| `OPENAI_TURN_DETECTION` | `server_vad` | `server_vad` or `semantic_vad`; both emit `speech_started` (barge-in). |
| `AUDIO_WIRE_FORMAT` | `pcmu` | `pcmu` passthrough (hot path) or `pcm16` transcode. |
| `TELNYX_API_KEY` / `_CONNECTION_ID` / `_FROM_NUMBER` / `_STREAM_URL` / `_WEBHOOK_URL` | — | required to actually dial; the server boots without them (for `/health`, compliance demos). |
| `TELNYX_PUBLIC_KEY` | "" | base64 Ed25519; "" = skip webhook verify (dev). |
| `AGENT_COMPANY` | `our company` | woven into the persona. |
| `AGENT_INSTRUCTIONS` | (logistics Maya) | full override of the system prompt. |
| `HUMAN_HANDOFF_NUMBER` | "" | warm-transfer target for `handoff_to_human`. |
| `CALL_MAX_DURATION_SECS` | `600` | 0 disables. |
| `CALL_IDLE_TIMEOUT_SECS` | `30` | 0 disables. |
| `COMPLIANCE_BYPASS_CALLING_HOURS` | `false` | `true`/`1` to skip the hours check (testing/demos only). |
| `DB_PATH` | `voice-agent.db` | SQLite file. |
| `BIND_PORT` | `8080` | |
| `API_AUTH_TOKEN` | "" | if set, `/calls` requires a matching `token` body field (header gap). |
| `VA_MODE` / `VA_TO` | `serve` / "" | CLI subcommand selection (argv gap). |

---

## What was verified (no live call)

- **`swc build` clean** for the full binary (11 modules) and the test binary.
- **57 assertions pass** (`./bin/test`): compliance (country classify, India +
  US conservative-across-zones calling hours at the Rust's exact instants, DNC,
  multi-reason, unknown-country, consent, bypass), tool dispatch + action
  routing, persona rendering, config helpers, the SQLite lifecycle +
  speech-time transcript ordering + global/account DNC scoping + events,
  the GA `session.update` wire shape (nested `audio.{input,output}`,
  `type:"realtime"`, `output_modalities`, format object `audio/pcmu`, 4 tools,
  transcription model+delay, optional reasoning/max-tokens omitted-unless-set),
  and the Telnyx/OpenAI frame builders.
- **Live HTTP loopback** against the running binary: `/health` -> `ok`,
  dashboard HTML, `/api/calls` -> JSON, `POST /calls` for a UK number ->
  `403 unknown_country`, for an Indian number out-of-hours ->
  `403 outside_calling_hours`, both **recorded** in SQLite as `status=blocked`
  with the reason code — the full compliance + persistence + routing path.
- **Live dial against the real Telnyx API**: with the calling-hours bypass on, an
  allowed call inserts a `queued` row, spawns the dial worker, and `http_post`s
  `api.telnyx.com`, which returned a genuine `10009 Authentication failed` (bad
  test key) mapped to a `502` — proving compliance->persist->dial->error-mapping.
  `/health` + `/api/calls` stayed responsive *during* the in-flight dial,
  confirming the acceptor is not blocked by the offloaded REST call.
- **Live on-box BRIDGE loopback** (`make loopback` / `scripts/run_loopback.sh`):
  the **real `Server.acceptor_loop` + real `Bridge`** code (unmodified), driven by
  a mock Telnyx WS client (`wsc_connect`) and an external OpenAI Realtime stand-in
  (`src/oa_mock.sw`, own VM). Proven, byte-for-byte, over real localhost WS
  traffic:
    - server spawns ONE per-call Bridge process on the Telnyx `start` frame
      (`call up: stream=…`),
    - the Bridge opens its private OpenAI client via the real
      `Bridge.ga_connect` -> `wsc_connect_tls` path (GA headers, no OpenAI-Beta)
      and sends the GA-nested `session.update` (`bridge live`),
    - `Telnyx.parse_inbound` resolves the call-control-id from the media `start`
      (`media start ccid=…`),
    - caller audio `QUJD` flows Telnyx -> `input_audio_buffer.append` -> OpenAI ->
      `response.output_audio.delta` -> `telnyx_media` and comes back out **with the
      identical payload** (the µ-law passthrough hot path), and
    - an `input_audio_buffer.speech_started` produces a Telnyx `clear`
      (barge-in). Exit code 0.

  This exercises the entire `{'ws_message'}`/`{'wsc_message'}` pump on real IPC +
  WebSockets — the only fakes are the two endpoints we lack creds for. A true
  end-to-end *phone* call additionally needs a Telnyx number + OpenAI key + a
  TLS swc build. The GA wire contract is already in place (no reconciliation
  pending — see the "GA wire contract" section below).
```

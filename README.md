# voice-agent (sw / swarmrt)

A low-latency **outbound AI voice agent**, ported from the Rust `snekghetti/voice-agent`
to the **sw** language on the **swarmrt** runtime.

```
POST /calls ─► Telnyx Call Control (REST dial) ─► callee answers
                                   │
        Telnyx Media Streaming WS (µ-law 8k, 20ms) ◄──────────┐
                                   │                           │
                        sw WS server (Server.sw)              audio back
                                   │ on `start`: spawn 1 process/call
                                   ▼
                        Bridge.sw  ◄── selective receive ──►  OpenAI Realtime WS
                        (the per-call pump)                   (wsc_connect_tls)
```

One **supervised sw process per call** bridges the two sockets with a single
selective-receive loop: caller audio arrives as `{'ws_message',conn,b64}`, model
audio/events as `{'wsc_message',oa,text}`. µ-law passthrough means the hot path
does **zero** transcode (base64 µ-law is ASCII end-to-end). Server-VAD barge-in,
4 function tools, compliance gate, SQLite call records.

This repo consumes swarmrt the way swarm-code does — it does **not** modify the
swarmrt repo. Frame builders/parsers and the wss client come from
`swarmrt/lib/Voice.sw` + the `wsc_*`/`ws_*`/`db_*`/`http_*` builtins.

## Quick start

```bash
cp .env.example .env && $EDITOR .env       # fill Telnyx + OpenAI creds
make test                                  # 66 + 34 structural assertions, no creds (PASSES TODAY)
make loopback                              # LIVE on-box bridge proof, no creds/TLS (PASSES TODAY)
make build                                 # bin/voice-agent (410 KB)
set -a; . ./.env; set +a
make run                                   # serve HTTP/WS on $BIND_PORT
# in another shell, trigger an outbound call (compliance-gated, billable):
curl -X POST localhost:8080/calls -H 'content-type: application/json' \
  -d '{"to":"+13125551234"}'
```

For a **live voice call** you also need swc rebuilt with TLS for the wss leg:

```bash
make -C /Users/sky/swarmrt SWARMRT_TLS=1
```

## CLI modes (selected by `VA_MODE` — swarmrt has no argv builtin)

| Mode | Command | What |
|---|---|---|
| serve (default) | `make run` | HTTP/WS server |
| call | `make call TO=+1312...` | place one outbound call via Telnyx REST |
| preflight | `make preflight` | open a Realtime session, confirm session.update accepted (needs TLS swc) |

## Modules

See `docs/RUNBOOK.md` for the full breakdown. Core: `src/Bridge.sw` (the per-call
pump), `src/Server.sw` (acceptor + routes), `src/Telnyx.sw` (Call Control REST +
media parse + webhook), `src/Tools.sw` (4 tools), `src/Compliance.sw`,
`src/Persona.sw`, `src/Db.sw`, `src/Recorder.sw`, `src/Config.sw`, `src/Main.sw`.
Test/proof: `src/test_voice_agent.sw`, `src/test_telnyx.sw`, `src/loopback.sw`
(orchestrator) + `src/oa_mock.sw` (external OpenAI stand-in), driven by
`scripts/run_loopback.sh`.

## Status & known gaps (read before a live call)

- `make test` is green; the server runs and a real Telnyx dial was verified live
  (returned Telnyx error `10009 Authentication failed` against `api.telnyx.com`
  with a fake key, proving the REST path + dial-body + auth headers reach Telnyx,
  while `/health` stayed responsive during the in-flight dial).
- `make loopback` is green: the **real** `Server` + `Bridge` carry a caller audio
  frame Telnyx -> OpenAI -> Telnyx (byte-identical) and a barge-in `clear`, over
  real localhost WebSockets, with an external OpenAI stand-in (`src/oa_mock.sw`).
  The audio pump is proven, not just structurally checked.
- **OpenAI wire contract is GA** (`gpt-realtime`), matching the Rust source
  exactly: `session.update` is GA-nested (`session.type:"realtime"`,
  `output_modalities`, `audio.input.{format,transcription,turn_detection}`,
  `audio.output.{format,voice}`), the format is the GA object
  `{"type":"audio/pcmu"}` (pcmu) / `{"type":"audio/pcm","rate":24000}` (pcm16),
  the connect sends `Authorization: Bearer` + optional `openai-safety-identifier`
  with **no** `OpenAI-Beta` header (`Bridge.ga_connect`, bypassing
  `Voice.realtime_connect` which hardcodes the beta header — a swarmrt-Voice gap
  for GA, documented in the runbook), and the inbound audio arm matches
  `response.output_audio.delta`. Optional model-gated keys (`reasoning.effort`,
  `max_output_tokens`, whisper `delay`) are omitted unless set. The loopback proof
  exercises this exact GA path. Verified by `t_session_update` / the GA dump.
- **Webhook Ed25519 verify** is stubbed (no crypto builtin in swarmrt): dev-skip
  when no key, fail-closed when a key is set. Production: shell out to `openssl`.
- **Inbound HTTP headers are not delivered** by swarmrt's `http_listen` (the C
  layer passes `""`), so the `POST /calls` bearer check falls back to a body
  `token` field, and webhook signature headers can't be read at all (verify is
  dev-skip / fail-closed). swarmrt gap — see runbook.
- Mid-call OpenAI reconnect is not implemented (ends the call on `wsc_close`).

See `docs/RUNBOOK.md` for the complete gap list and production runbook.

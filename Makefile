# voice-agent (sw/swarmrt) — build/test/run
# Consumes swarmrt as a sibling toolchain (like swarm-code). Does NOT build swarmrt.
# A LIVE voice call additionally needs swc built with TLS: `make -C $(SWARMRT) SWARMRT_TLS=1`.

SWARMRT ?= /Users/sky/swarmrt
SWC     := $(SWARMRT)/bin/swc
SRC     := src
BIN     := bin
export SW_QUIET = 1

# Stdlib (Voice.sw etc.) auto-resolves from $(SWARMRT)/lib. Local modules
# auto-import from $(SRC) by being adjacent to the entry file.

.PHONY: all build test loopback run call preflight clean tls-note

all: build

# Full server binary (entry: src/Main.sw -> main()).
build: $(BIN)
	$(SWC) build $(SRC)/Main.sw -o $(BIN)/voice-agent
	@echo "built $(BIN)/voice-agent"

# Structural + loopback tests (no creds, no network).
test: $(BIN)
	$(SWC) build $(SRC)/test_voice_agent.sw -o $(BIN)/test
	$(SWC) build $(SRC)/test_telnyx.sw      -o $(BIN)/test_telnyx
	$(BIN)/test
	$(BIN)/test_telnyx

# On-box bridge loopback proof: real Server + real Bridge, mock Telnyx caller,
# external oa_mock (own VM). No creds, no TLS. Asserts the full audio loop +
# barge-in. Exit 0 = verified.
loopback:
	./scripts/run_loopback.sh

# Run the HTTP/WS server (default mode). Needs .env loaded.
run: build
	VA_MODE=serve $(BIN)/voice-agent

# Place one outbound call: `make call TO=+13125551234`. Hits Telnyx REST.
call: build
	VA_MODE=call VA_TO=$(TO) $(BIN)/voice-agent

# Open a real Realtime session and confirm session.update is accepted.
# Requires a TLS-enabled swc (see tls-note) + OPENAI_API_KEY.
preflight: build
	VA_MODE=preflight $(BIN)/voice-agent

tls-note:
	@echo "For wss (OpenAI Realtime / live calls) rebuild swc with TLS:"
	@echo "  make -C $(SWARMRT) SWARMRT_TLS=1 && cp $(SWARMRT)/bin/swc <here>"

$(BIN):
	mkdir -p $(BIN)

clean:
	rm -rf $(BIN)/voice-agent $(BIN)/test $(BIN)/test_telnyx $(BIN)/*.dSYM

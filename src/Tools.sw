# Tools.sw — agent function tools: the JSON-schema definitions advertised to the
# model, and the dispatch logic run when the model calls one.
#
# Port of `openai/tools.rs`. The four tools mirror the Spawn Frontline spec:
#   qualify_lead     — record BANT (budget / authority / need / timeline)
#   book_meeting     — book a follow-up (email + ISO slot)
#   handoff_to_human — warm-transfer the live call to a human rep
#   end_call         — politely hang up
#
# Rust splits "what should happen" (a `ToolAction` enum) from "doing the
# telephony side-effect" (the bridge). We keep that split: `dispatch` returns
#   {output_json_string, action}
# where `action` is one of the tuples:
#   {'continue'}
#   {'hangup', opt_out_bool}     # opt_out 'true' => add callee to DNC
#   {'transfer', to_number}
# The Bridge performs the side-effect, exactly as bridge.rs:489 does.

module Tools

export [definitions, dispatch]

# The JSON-schema tool definitions advertised in session.update.
# Faithful to tools.rs:35 `definitions()`. Returned as a decoded sw list so the
# caller can drop it straight into the session map; Voice/json_encode serializes.
fun definitions() {
  [
    %{
      type: "function",
      name: "qualify_lead",
      description: "Record BANT qualification details as you learn them.",
      parameters: %{
        type: "object",
        properties: %{
          budget: %{type: "string", description: "Budget signal, if any."},
          authority: %{type: "string", description: "Is this person a decision maker?"},
          need: %{type: "string", description: "The need/pain in their words."},
          timeline: %{type: "string", description: "When they want to act."},
          qualified: %{type: "boolean", description: "Overall: is this a qualified lead?"}
        },
        required: ["qualified"]
      }
    },
    %{
      type: "function",
      name: "book_meeting",
      description: "Book a follow-up meeting once the lead is qualified and agrees.",
      parameters: %{
        type: "object",
        properties: %{
          name: %{type: "string"},
          email: %{type: "string", description: "Contact email for the invite."},
          slot_iso: %{type: "string", description: "Requested time, ISO 8601."}
        },
        required: ["email", "slot_iso"]
      }
    },
    %{
      type: "function",
      name: "handoff_to_human",
      description: "Warm-transfer the call to a human rep (on request, complaint, or anger).",
      parameters: %{
        type: "object",
        properties: %{
          reason: %{type: "string", description: "Why the handoff is needed."}
        }
      }
    },
    %{
      type: "function",
      name: "end_call",
      description: "Politely end the call. Say your closing line BEFORE calling this.",
      parameters: %{
        type: "object",
        properties: %{
          reason: %{type: "string", description: "Why the call is ending."},
          opt_out: %{type: "boolean", description: "Set true ONLY if the person asked to be removed from the list / not be called again. Adds them to the do-not-call list."}
        }
      }
    }
  ]
}

# Run a tool call. `name` is the tool, `args` is the decoded-JSON args map (may be
# nil/empty — tolerated, never crashes the call, matching bridge.rs:476),
# `handoff_number` is the configured warm-transfer target ("" = none).
# Returns {output_json_string, action_tuple}. Faithful to tools.rs:101 `dispatch`.
fun dispatch(name, args, handoff_number) {
  case name {
    "qualify_lead" ->
      # No CRM wiring yet — acknowledge (Rust records via structured log).
      ({json_encode(%{ok: 'true', recorded: 'true'}), {'continue'}})

    "book_meeting" ->
      # No calendar integration yet: acknowledge as pending so the model
      # confirms without over-promising (tools.rs:110).
      ({json_encode(%{ok: 'true', status: "pending", note: "calendar integration not wired yet"}), {'continue'}})

    "handoff_to_human" ->
      case handoff_number {
        "" ->
          ({json_encode(%{ok: 'false', error: "no human is available to transfer to right now"}), {'continue'}})
        _ ->
          ({json_encode(%{ok: 'true', transferring: 'true'}), {'transfer', handoff_number}})
      }

    "end_call" ->
      opt_out = tool_bool(args, 'opt_out')
      ({json_encode(%{ok: 'true', ending: 'true'}), {'hangup', opt_out}})

    _ ->
      # Unknown tool is safe (tools.rs:146).
      ({json_encode(%{ok: 'false', error: "unknown tool"}), {'continue'}})
  }
}

# Read a boolean field from the decoded args map, defaulting to 'false'.
# JSON true decodes to the atom 'true' in sw; tolerate nil/missing.
fun tool_bool(args, key) {
  case args {
    nil -> 'false'
    _ ->
      v = map_get(args, key)
      case v { 'true' -> 'true' "true" -> 'true' _ -> 'false' }
  }
}

# oa_mock.sw — a stand-in OpenAI Realtime WS server for the loopback proof.
#
# Runs in its OWN swarmrt VM (own OS process) so the REAL Bridge in the
# voice-agent VM can wsc_connect_tls to it WITHOUT the in-VM blocking-connect
# deadlock (see loopback.sw / RUNBOOK "in-VM connect" gap). It models only the
# slice of the Realtime protocol the Bridge depends on:
#
#   session.update            -> session.updated         (unblocks the greeting)
#   response.create           -> (greeting / narration ask — acknowledged, silent)
#   input_audio_buffer.append -> response.output_audio.delta with the SAME b64
#                                (speech-to-speech echo), and ONCE an
#                                input_audio_buffer.speech_started to drive barge-in.
#
# It speaks the GA event name response.output_audio.delta, which is exactly the
# primary arm Bridge.handle_openai matches — so the loopback exercises the real
# outbound audio path.

module Main

import Voice

fun main() {
  http_listen(8091)
  print("oa_mock: OpenAI Realtime stand-in listening on ws://0.0.0.0:8091")
  loop('false')
}

fun loop(barged) {
  receive {
    {'ws_message', conn, text} ->
      case Voice.openai_type(text) {
        "session.update" ->
          print("oa_mock: <- session.update  -> session.updated")
          ws_send(conn, json_encode(%{type: "session.updated"}))
          loop(barged)
        "response.create" ->
          print("oa_mock: <- response.create (greeting/narration)")
          loop(barged)
        "input_audio_buffer.append" ->
          b64 = Voice.frame_field(text, "audio")
          print("oa_mock: <- append -> response.output_audio.delta (echo)")
          ws_send(conn, json_encode(%{type: "response.output_audio.delta", delta: b64}))
          b2 = case barged {
            'false' ->
              print("oa_mock: -> input_audio_buffer.speech_started (barge-in)")
              ws_send(conn, json_encode(%{type: "input_audio_buffer.speech_started"}))
              'true'
            _ -> barged
          }
          loop(b2)
        "conversation.item.create" ->
          loop(barged)
        _ ->
          loop(barged)
      }
    {'ws_close', _c} -> loop(barged)
    _ -> loop(barged)
  }
}

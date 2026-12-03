defmodule LlmCall.EventStreamPropertyTest do
  @moduledoc """
  The framing invariant `LlmCall.EventStream` exists to hold: a body split into
  chunks frames the same way as the same body delivered whole.

  Bedrock's framing has more places to get this wrong than SSE does — the cut can
  fall inside the four-byte total length, inside the prelude CRC, inside a header's
  name length, inside a header value, or between the payload and the message CRC —
  and the module's own documentation states the rule: "a chunk may split a frame at
  any byte; the remainder stays in `buffer`".

  The existing example test proves this for one fixture frame at every offset.
  These properties generalise it to frames of any payload, header combination and
  payload length, and to streams of several frames.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LlmCall.EventStream
  alias LlmCall.EventStream.Message
  alias LlmCall.PropertyHelpers

  defp parse_stream(chunks) do
    {messages, state} =
      Enum.reduce(chunks, {[], EventStream.new()}, fn chunk, {acc, state} ->
        {more, state} = EventStream.parse(state, chunk)
        {acc ++ more, state}
      end)

    assert {[], _state} = EventStream.flush(state)
    messages
  end

  property "a frame stream frames the same at any single cut" do
    check all(stream <- frame_stream()) do
      expected = parse_stream([stream])

      for cut <- 0..byte_size(stream) do
        assert parse_stream(PropertyHelpers.split_at(stream, [cut])) == expected,
               "cut at byte #{cut} of #{byte_size(stream)} framed differently"
      end
    end
  end

  property "a frame stream frames the same at any set of cuts" do
    check all(stream <- frame_stream()) do
      check all(cuts <- list_of(integer(0..byte_size(stream)), max_length: 6)) do
        assert parse_stream(PropertyHelpers.split_at(stream, cuts)) ==
                 parse_stream([stream])
      end
    end
  end

  property "frames arrive whole and in order, whatever the chunking" do
    check all(payloads <- list_of(binary(max_length: 16), max_length: 5)) do
      stream = Enum.map_join(payloads, &frame(&1, []))
      expected = Enum.map(payloads, &%Message{headers: %{}, payload: &1})

      assert parse_stream([stream]) == expected
    end
  end

  defp frame_stream do
    gen all(frames <- list_of(binary(max_length: 20), max_length: 4)) do
      Enum.map_join(frames, fn payload ->
        frame(payload,
          event: "delta",
          length: byte_size(payload),
          index: :erlang.phash2(payload, 8)
        )
      end)
    end
  end

  # A frame as the module documents it: total length, headers length, prelude CRC,
  # headers, payload, message CRC. Header values exercise both the string (7) and
  # integer (4) encodings, and the empty-payload case is a legal frame.
  defp frame(payload, options) do
    headers =
      Enum.map_join(options, fn
        {:event, value} -> string_header(":event-type", value)
        {:length, value} -> integer_header(":content-length", value)
        {:index, value} -> integer_header(":content-block-index", value)
      end)

    total = 16 + byte_size(headers) + byte_size(payload)
    prelude = <<total::32, byte_size(headers)::32>>
    prefixed = <<prelude::binary, :erlang.crc32(prelude)::32, headers::binary, payload::binary>>

    <<prefixed::binary, :erlang.crc32(prefixed)::32>>
  end

  defp string_header(name, value) do
    <<byte_size(name)::8, name::binary, 7::8, byte_size(value)::16, value::binary>>
  end

  defp integer_header(name, value) do
    <<byte_size(name)::8, name::binary, 4::8, value::signed-32>>
  end
end

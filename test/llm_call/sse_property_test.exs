defmodule LlmCall.SSEPropertyTest do
  @moduledoc """
  The framing invariant `LlmCall.SSE` exists to hold: a body split into chunks
  frames the same way as the same body delivered whole.

  `buffer` and `cr_pending?` are carried across calls for exactly this reason, and
  the ways to break it are not obvious — a chunk that ends mid-line, a CRLF split
  between chunks, a `retry:` hint in a block the flush path sees but the parse
  path did not. A provider flushes at arbitrary points, so a violation here is a
  rare production failure rather than a test failure.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LlmCall.SSE

  defp payloads(chunks) do
    {complete, state} =
      Enum.reduce(chunks, {[], SSE.new()}, fn chunk, {acc, state} ->
        {more, state} = SSE.parse(state, chunk)
        {acc ++ more, state}
      end)

    {trailing, state} = SSE.flush(state)
    {complete ++ trailing, state.retry_ms}
  end

  property "a body frames the same however it is cut into chunks" do
    check all(chunks <- list_of(binary(max_length: 40), max_length: 20)) do
      assert payloads(chunks) == payloads([Enum.join(chunks)])
    end
  end

  property "cutting a well-formed stream at any byte still frames its events" do
    check all(wire <- well_formed_stream()) do
      expected = expected_payloads(wire)

      for cut <- 0..byte_size(wire) do
        {payloads, _retry} = payloads(split_at(wire, [cut]))

        assert payloads == expected,
               "cut at byte #{cut} of #{inspect(wire)} framed #{inspect(payloads)}"
      end
    end
  end

  property "a complete stream leaves nothing for the flush path" do
    check all(wire <- well_formed_stream()) do
      {_payloads, state} = SSE.parse(SSE.new(), wire)
      assert state.buffer == ""

      assert SSE.flush(state) ==
               {[], %SSE{buffer: "", cr_pending?: false, retry_ms: state.retry_ms}}
    end
  end

  # A stream made only of events that end with their blank line, plus the
  # payloads the whole-body path must produce from it.
  defp well_formed_stream do
    gen all(events <- list_of(sse_event(), max_length: 4)) do
      Enum.map_join(events, "", &elem(&1, 0))
    end
  end

  defp expected_payloads(wire) do
    {payloads, _retry} = payloads([wire])
    payloads
  end

  defp split_at(wire, cuts) do
    bounds =
      cuts
      |> Enum.map(&min(&1, byte_size(wire)))
      |> Enum.sort()
      |> Enum.uniq()

    do_split(wire, bounds, 0)
  end

  defp do_split(wire, [], offset), do: [remaining(wire, offset)]

  defp do_split(wire, [bound | rest], offset) do
    [binary_part(wire, offset, bound - offset) | do_split(wire, rest, bound)]
  end

  defp remaining(wire, offset), do: binary_part(wire, offset, byte_size(wire) - offset)

  defp sse_event do
    one_of([
      text_event(),
      crlf_text_event(),
      crlf_multi_data_event(),
      multi_data_event(),
      named_event(),
      retry_event(),
      comment_event()
    ])
  end

  defp text_event do
    gen all(text <- text_without_newline()) do
      {"data: " <> text <> "\n\n", [text]}
    end
  end

  # CRLF line endings are legal SSE, and a chunk boundary can fall between the
  # `\r` and the `\n`, which is what `cr_pending?` exists to remember.
  defp crlf_text_event do
    gen all(text <- text_without_newline()) do
      {"data: " <> text <> "\r\n\r\n", [text]}
    end
  end

  # The dangerous shape: a CRLF *between* two data lines of one event, so a cut
  # inside it makes the second line look like a new event unless `cr_pending?`
  # remembers the split.
  defp crlf_multi_data_event do
    gen all(first <- text_without_newline(), second <- text_without_newline()) do
      {"data: " <> first <> "\r\ndata: " <> second <> "\r\n\r\n", [first <> "\n" <> second]}
    end
  end

  defp multi_data_event do
    gen all(first <- text_without_newline(), second <- text_without_newline()) do
      {"data: " <> first <> "\ndata: " <> second <> "\n\n", [first <> "\n" <> second]}
    end
  end

  defp named_event do
    gen all(name <- text_without_newline(), text <- text_without_newline()) do
      {"event: " <> name <> "\ndata: " <> text <> "\n\n", [text]}
    end
  end

  defp retry_event do
    gen all(ms <- integer(0..60_000)) do
      {"retry: " <> Integer.to_string(ms) <> "\n\n", []}
    end
  end

  defp comment_event do
    gen all(text <- text_without_newline()) do
      {": " <> text <> "\n\n", []}
    end
  end

  defp text_without_newline do
    string(:alphanumeric, min_length: 1, max_length: 12)
  end
end

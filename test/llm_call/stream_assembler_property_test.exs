defmodule LlmCall.StreamAssemblerPropertyTest do
  @moduledoc """
  Properties of streamed tool-call assembly.

  `LlmCall.StreamAssembler` accumulates argument fragments across events, so the
  same JSON can arrive in one delta or several. The fragment boundaries are the
  provider's choice, not the caller's — a provider may flush mid-token — so
  assembly must not depend on them. That is the same claim the SSE properties make
  about bytes, one level up.

  The rest are the assembler's own contract: finishing twice must not invent calls,
  and a `:message_stop` must finalise exactly what `finish/1` would.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LlmCall.{PropertyHelpers, StreamAssembler, StreamDelta, StreamEvent, ToolCall}

  @default_max 8 * 1024 * 1024

  defp decoder(input) do
    case :json.decode(input) do
      value when is_map(value) -> {:ok, value}
      _other -> {:error, "not an object"}
    end
  rescue
    _error -> {:error, "invalid json"}
  end

  defp assemble(events), do: assemble(events, @default_max)

  defp assemble(events, max) do
    assembler = StreamAssembler.new(json_decoder: &decoder/1, max_argument_bytes: max)

    {calls, assembler} =
      Enum.reduce(events, {[], assembler}, fn event, {acc, assembler} ->
        {:ok, assembler, more} = StreamAssembler.feed(assembler, event)
        {acc ++ more, assembler}
      end)

    {:ok, assembler, final} = StreamAssembler.finish(assembler)
    {calls ++ final, assembler}
  end

  defp start(index, id, name) do
    %StreamEvent{
      type: :tool_call_start,
      index: index,
      delta: %StreamDelta.ToolCall{id: id, name: name, index: index}
    }
  end

  defp delta(index, fragment) do
    %StreamEvent{
      type: :tool_call_delta,
      index: index,
      delta: %StreamDelta.ToolCall{arguments: fragment, index: index}
    }
  end

  defp stop(index), do: %StreamEvent{type: :tool_call_stop, index: index}

  property "arguments assemble the same however the provider splits them" do
    check all(arguments <- json_object()) do
      {whole, _assembler} = assemble([start(0, "c1", "f"), delta(0, arguments), stop(0)])
      assert [%ToolCall{arguments: %{}}] = whole

      check all(cuts <- list_of(integer(0..byte_size(arguments)), max_length: 4)) do
        events =
          [start(0, "c1", "f")] ++
            Enum.map(PropertyHelpers.split_at(arguments, cuts), &delta(0, &1)) ++
            [stop(0)]

        {split, _assembler} = assemble(events)

        assert split == whole,
               "splitting #{inspect(arguments)} at #{inspect(cuts)} assembled differently"
      end
    end
  end

  property "finishing twice returns nothing the second time" do
    check all(arguments <- json_object()) do
      {[call], assembler} = assemble([start(0, "c1", "f"), delta(0, arguments)])

      assert %ToolCall{id: "c1", name: "f"} = call
      assert {:ok, _assembler, []} = StreamAssembler.finish(assembler)
    end
  end

  property "a message_stop finalises exactly what finish/1 would" do
    check all(arguments <- json_object()) do
      events = [start(0, "c1", "f"), delta(0, arguments)]

      {via_stop, _assembler} = assemble(events ++ [%StreamEvent{type: :message_stop}])
      {via_finish, _assembler} = assemble(events)

      assert via_stop == via_finish
    end
  end

  # The bound exists because fragments accumulate across events, out of reach of
  # any single frame's cap. What it promises is exact: past the cap the call keeps
  # the first `max_argument_bytes` bytes and says so, and that prefix cannot depend
  # on where the provider split the JSON.
  property "past the cap the kept prefix is exactly max_argument_bytes" do
    check all(arguments <- json_object()) do
      check all(max <- integer(1..(byte_size(arguments) + 4))) do
        check all(cuts <- list_of(integer(0..byte_size(arguments)), max_length: 3)) do
          events =
            [start(0, "c1", "f")] ++
              Enum.map(PropertyHelpers.split_at(arguments, cuts), &delta(0, &1)) ++
              [stop(0)]

          {[call], _assembler} = assemble(events, max)
          assert_capped(call, arguments, max)
        end
      end
    end
  end

  # A provider may carry the whole argument string on the stop event instead of
  # streaming it. That path must obey the same bound: otherwise one event bypasses
  # the cap that exists to stop a call from holding unbounded memory.
  property "arguments carried by a stop event obey the same cap" do
    check all(arguments <- json_object()) do
      check all(max <- integer(1..(byte_size(arguments) + 4))) do
        stop = %StreamEvent{
          type: :tool_call_stop,
          index: 0,
          delta: %StreamDelta.ToolCall{arguments: arguments, index: 0}
        }

        {[call], _assembler} = assemble([start(0, "c1", "f"), stop], max)
        assert_capped(call, arguments, max)
      end
    end
  end

  defp assert_capped(call, arguments, max) when byte_size(arguments) > max do
    assert call.arguments == nil
    assert call.arguments_error == {:too_large, max}
    assert call.raw_arguments == binary_part(arguments, 0, max)
  end

  defp assert_capped(call, arguments, _max) do
    assert call.arguments_error == nil
    assert call.raw_arguments == arguments
    assert is_map(call.arguments)
  end

  defp json_object do
    gen all(
          pairs <-
            list_of(
              {string(:alphanumeric, min_length: 1, max_length: 6),
               one_of([string(:alphanumeric, max_length: 8), integer(), boolean()])},
              max_length: 3
            )
        ) do
      pairs |> Map.new() |> :json.encode() |> IO.iodata_to_binary()
    end
  end
end

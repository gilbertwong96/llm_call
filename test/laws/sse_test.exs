defmodule LlmCall.Laws.SSETest do
  @moduledoc """
  Laws about server-sent event framing.

  The property under test is that a body split into arbitrary chunks frames the
  same way as the same body delivered whole. `LlmCall.SSE` carries `buffer` and
  `cr_pending?` across calls precisely to make this hold, so a bug in either
  would show up as a counterexample here rather than as a rare failure in
  production when a provider flushes mid-event.
  """

  use ExUnit.Case, async: true
  use Lynx.Case

  alias LlmCall.SSE

  def payloads(chunks) when is_list(chunks), do: payloads(chunks, SSE.new())

  def payloads([], state), do: trailing(state)

  def payloads([chunk | rest], state) do
    {more, state} = SSE.parse(state, chunk)
    more ++ payloads(rest, state)
  end

  def trailing(state) do
    {more, _state} = SSE.flush(state)
    more
  end

  def concat([]), do: ""
  def concat([head | tail]), do: head <> concat(tail)

  def is_binary_list([]), do: true
  def is_binary_list([head | tail]), do: is_binary(head) and is_binary_list(tail)
  def is_binary_list(_other), do: false

  laws "sse framing" do
    cutoff &LlmCall.SSE.codec_input/2

    law split_invariance(chunks),
      requires: is_binary_list(chunks) and byte_size(concat(chunks)) < 1000,
      expects: payloads(chunks) == payloads([concat(chunks)])
  end
end

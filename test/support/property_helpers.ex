defmodule LlmCall.PropertyHelpers do
  @moduledoc """
  Shared helpers for the property tests.

  The framing properties all state the same claim — a body frames the same however
  it is cut — so they all need to cut a binary at arbitrary byte offsets.
  """

  @doc """
  Cuts `binary` at the given byte offsets.

  Offsets past the end are clamped, duplicates removed and order restored, so a
  generated cut list can be arbitrary. A zero offset and the end of the binary are
  both legal cuts: the first chunk or the last one may be empty, which a provider
  can send.
  """
  @spec split_at(binary(), [integer()]) :: [binary()]
  def split_at(binary, cuts) do
    bounds =
      cuts
      |> Enum.map(&min(&1, byte_size(binary)))
      |> Enum.sort()
      |> Enum.uniq()

    do_split(binary, bounds, 0)
  end

  defp do_split(binary, [], offset), do: [remaining(binary, offset)]

  defp do_split(binary, [bound | rest], offset) do
    [binary_part(binary, offset, bound - offset) | do_split(binary, rest, bound)]
  end

  defp remaining(binary, offset), do: binary_part(binary, offset, byte_size(binary) - offset)
end

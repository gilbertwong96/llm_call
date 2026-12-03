defmodule LlmCall.Embedding.Request do
  @moduledoc """
  A provider-neutral embedding request.

  This is a separate request from `LlmCall.Request` on purpose: an embedding
  endpoint takes one input or a batch of inputs and returns vectors, not a
  conversation turn or a prompt to generate from.

  `purpose` distinguishes text stored in a vector index from the query searched
  against it, and `dimensions` asks for a truncated vector. A provider that lacks
  either says so in its capabilities, and the adapter refuses a value the codec
  cannot carry instead of dropping it.
  """

  @type t :: %__MODULE__{
          model: String.t(),
          input: String.t() | [String.t()],
          purpose: :document | :query | nil,
          dimensions: pos_integer() | nil,
          provider_options: map(),
          params: map()
        }

  defstruct model: nil,
            input: nil,
            purpose: nil,
            dimensions: nil,
            provider_options: %{},
            params: %{}
end

defmodule LlmCall.Embedding.Response do
  @moduledoc """
  The result of an embedding call.

  `embeddings` is ordered by `LlmCall.Embedding.Vector.index`, so it lines up with
  the request's `input`. `raw` follows `capture_raw`, like the completion and media
  responses.
  """

  @type t :: %__MODULE__{
          embeddings: [LlmCall.Embedding.Vector.t()],
          model: String.t() | nil,
          usage: LlmCall.Usage.t() | nil,
          raw: map() | nil
        }

  defstruct embeddings: [], model: nil, usage: nil, raw: nil
end

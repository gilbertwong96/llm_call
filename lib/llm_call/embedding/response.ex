defmodule LlmCall.Embedding.Response do
  @moduledoc """
  The result of an embedding call.

  `embeddings` is ordered by `LlmCall.Embedding.Vector.index`, so it lines up with
  the request's `input`. One vector per input is the contract, but the decode path
  never sees the request, so a `2xx` body that carries fewer vectors cannot be
  detected there; a caller that depends on the count should check
  `length(embeddings)` against the input. `raw` follows `capture_raw`, like the
  completion and media responses.
  """

  @type t :: %__MODULE__{
          embeddings: [LlmCall.Embedding.Vector.t()],
          model: String.t() | nil,
          usage: LlmCall.Usage.t() | nil,
          raw: map() | nil
        }

  defstruct embeddings: [], model: nil, usage: nil, raw: nil
end

defmodule LlmCall.Embedding.Vector do
  @moduledoc """
  One embedding vector and the position of the input it answers.

  `index` lets a caller re-pair vectors with a batch whose response arrives out of
  order. A codec uses the provider's own index when it sends one and the position
  in the response array when it does not, so
  `LlmCall.Embedding.Response.embeddings` is ordered by the input it belongs to.
  """

  @type t :: %__MODULE__{values: [float()], index: non_neg_integer()}

  defstruct values: [], index: 0
end

defmodule LlmCall.Embedding.Capabilities do
  @moduledoc """
  The embedding surface a codec declares.

  `purpose` enumerates the accepted purposes: `purpose: []` means the codec cannot
  express one, and a request that sets it is a validation error rather than a
  silent drop. `dimensions: false` says the same about truncating a vector, and
  `batch: false` says the endpoint takes one input per request.

  `max_batch` is the largest list the endpoint accepts; it is ignored when
  `batch: false`, so a single-input codec needs no value. A request knob left `nil`
  means "the provider default" and is always accepted.
  """

  @type t :: %__MODULE__{
          purpose: [:document | :query],
          dimensions: boolean(),
          batch: boolean(),
          max_batch: pos_integer() | nil
        }

  defstruct purpose: [], dimensions: false, batch: false, max_batch: nil
end

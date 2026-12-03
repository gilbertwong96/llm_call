defmodule LlmCall.Embedding.Codec do
  @moduledoc """
  The behaviour every embedding adapter implements.

  `encode_embedding/2` and `decode_embedding/2` are family-unique on purpose: they
  must not be `encode_request/2` or `decode_response/2`. Dispatch identifies a
  codec's family by a callback name, so a shared name would let a codec from
  another family pass this family's guard and crash inside it.
  `validate_request/2` and `decode_error/2` keep their shared names, as they do
  across the completion and media behaviours.

  An embedding codec has no stream and no operation to poll: one call is one wire
  request that returns vectors. `encode_embedding/2` validates first, like the
  completion side.
  """

  @callback info() :: LlmCall.Codec.Info.t()

  @callback capabilities(LlmCall.Embedding.Request.t(), LlmCall.Config.t()) ::
              LlmCall.Embedding.Capabilities.t()

  @callback validate_request(LlmCall.Embedding.Request.t(), LlmCall.Config.t()) ::
              :ok | {:error, LlmCall.Error.t()}

  @callback encode_embedding(LlmCall.Embedding.Request.t(), LlmCall.Config.t()) ::
              {:ok, LlmCall.EncodedRequest.t()} | {:error, LlmCall.Error.t()}

  @callback decode_embedding(LlmCall.wire_value(), LlmCall.Config.t()) ::
              {:ok, LlmCall.Embedding.Response.t()} | {:error, LlmCall.Error.t()}

  @callback decode_error(LlmCall.wire_value(), LlmCall.Config.t()) :: LlmCall.Error.t()
end

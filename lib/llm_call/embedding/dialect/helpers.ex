defmodule LlmCall.Embedding.Dialect.Helpers do
  @moduledoc """
  Helpers every embedding codec states the same way.

  `LlmCall.Dialect.Helpers` is the surface the three families share. This module
  holds the parts that depend on embedding vocabulary — an embedding endpoint
  takes no `params`, its native options arrive under one namespace, and its
  failures are named after the codec — so a second and third codec add a dialect
  rather than another copy of the same functions.

  A codec keeps its own name and namespace and passes them in; nothing here
  knows which codec called it.
  """

  alias LlmCall.{Config, Error}
  alias LlmCall.Dialect.Helpers

  @doc """
  Validates the codec's params map.

  An embedding request states its input, purpose and dimensions as fields of
  `LlmCall.Embedding.Request`, so no codec declares a `params` key: an unsupported
  key is a validation error, never a field silently dropped from the wire.
  """
  @spec validate_params(term(), Helpers.codec()) :: :ok | {:error, Error.t()}
  def validate_params(params, codec) when is_map(params),
    do: Helpers.validate_param_keys(params, [], codec)

  def validate_params(_params, codec), do: Helpers.error(codec, "params must be a map")

  @doc """
  Reads the provider options one codec consumes.

  `namespace` is the codec's own key (`:openai`, `:gemini`, `:bedrock`). A
  namespace neither the request nor the config sets is an empty map, so a codec
  can merge the result into its body unconditionally.
  """
  @spec provider_options(LlmCall.Embedding.Request.t(), Config.t(), atom()) :: map()
  def provider_options(%LlmCall.Embedding.Request{} = request, %Config{} = config, namespace) do
    request
    |> Config.provider_options(config)
    |> Map.get(namespace, %{})
  end

  @doc """
  Encodes a model id as one URL path segment.

  Bedrock model ids carry `:`, and an inference-profile ARN carries `/` and `:`
  as well; the endpoint path names the id as a single segment, so every byte
  outside the unreserved set is percent-encoded and the transport signs the
  encoded form verbatim.
  """
  @spec encode_model(String.t()) :: String.t()
  def encode_model(model), do: URI.encode(model, &URI.char_unreserved?/1)

  @doc """
  Builds an invalid-response error prefixed with the codec name.

  A `2xx` body the codec cannot read is the codec's own failure, not the
  provider's, so it names the codec and the expected shape.
  """
  @spec invalid_response(Helpers.codec(), String.t()) :: Error.t()
  def invalid_response(codec, message),
    do: %Error{kind: :invalid_response, message: "#{codec}: " <> message}
end

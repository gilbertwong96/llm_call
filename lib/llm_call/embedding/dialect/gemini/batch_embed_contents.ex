defmodule LlmCall.Embedding.Dialect.Gemini.BatchEmbedContents do
  @moduledoc """
  Gemini embeddings (`POST /v1beta/models/{model}:batchEmbedContents`).

  `input` is one string or a list of strings, and each becomes one `requests[]`
  entry; the batch endpoint answers a single input the same way, so one codec
  covers both. The path takes the bare model id — a leading `models/` is stripped —
  while every `requests[]` entry names its model as `models/<id>`.

  `purpose` is the request's `taskType`: `:document` is `RETRIEVAL_DOCUMENT` and
  `:query` is `RETRIEVAL_QUERY`. A `nil` purpose sends no `taskType`, leaving the
  provider's default. `dimensions` is `outputDimensionality` in every entry; the
  wire can carry it, and a model that does not support truncation answers with a
  provider error.

  `max_batch` is `nil`: the provider enforces its own batch limit, which it does
  not state in the endpoint's description, so this codec refuses only an empty
  list.

  `provider_options.gemini` (or its `:google` alias) merges into the top-level
  body, where `requests` is reserved and the only field the endpoint reads, so a
  per-entry field such as `title` cannot be expressed: sent at the top level it is
  a provider error, not a validation error.

  The documented `batchEmbedContents` response carries only `embeddings`; when a
  `usageMetadata` does appear, `input_tokens` comes from `promptTokenCount` and no
  total is read.
  """

  use LlmCall.Embedding.Dialect.Adapter,
    codec: :gemini_embeddings,
    namespaces: [:gemini, :google]

  alias LlmCall.Embedding.Dialect.Helpers, as: EmbeddingHelpers

  @api_version "v1beta"
  @headers [{"content-type", "application/json"}]
  @reserved_keys ~w(requests)
  @retryable_codes ~w(RESOURCE_EXHAUSTED UNAVAILABLE INTERNAL DEADLINE_EXCEEDED)

  @impl true
  @spec info() :: Codec.Info.t()
  def info do
    %Codec.Info{name: @codec, protocol: @codec, version: @api_version, ir_version: 1}
  end

  @impl true
  @spec capabilities(Request.t(), Config.t()) :: Capabilities.t()
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [:document, :query], dimensions: true, batch: true, max_batch: nil}
  end

  @impl true
  @spec encode_embedding(Request.t(), Config.t()) ::
          {:ok, EncodedRequest.t()} | {:error, Error.t()}
  def encode_embedding(%Request{} = request, %Config{} = config) do
    with :ok <- validate_request(request, config) do
      model = bare_model(request.model)

      body =
        %{"requests" => Enum.map(inputs(request.input), &embed_request(&1, model, request))}
        |> Config.deep_merge(provider_options(request, config))

      {:ok, Helpers.post("/#{@api_version}/models/#{model}:batchEmbedContents", @headers, body)}
    end
  end

  @impl true
  @spec decode_embedding(LlmCall.wire_value(), Config.t()) ::
          {:ok, Response.t()} | {:error, Error.t()}
  def decode_embedding(%{"embeddings" => [_ | _] = entries} = payload, %Config{} = config) do
    with {:ok, embeddings} <- decode_vectors(entries) do
      {:ok,
       %Response{
         embeddings: embeddings,
         model: nil,
         usage: decode_usage(payload["usageMetadata"]),
         raw: Helpers.capture_response(config, payload)
       }}
    end
  end

  def decode_embedding(%{"embeddings" => []}, %Config{} = _config) do
    {:error, invalid_response("payload has an empty embeddings list")}
  end

  def decode_embedding(_term, _config) do
    {:error, invalid_response("payload has no embedding data")}
  end

  @impl true
  @spec decode_error(LlmCall.wire_value(), Config.t()) :: Error.t()
  def decode_error(payload, %Config{} = config) do
    Helpers.decode_provider_error(payload, config, @codec, ["status"], @retryable_codes)
  end

  defp inputs(input) when is_binary(input), do: [input]
  defp inputs(input) when is_list(input), do: input

  defp embed_request(text, model, request) do
    %{
      "model" => "models/" <> model,
      "content" => %{"parts" => [%{"text" => text}]}
    }
    |> Helpers.maybe_put("taskType", task_type(request.purpose))
    |> Helpers.maybe_put("outputDimensionality", request.dimensions)
  end

  defp task_type(:document), do: "RETRIEVAL_DOCUMENT"
  defp task_type(:query), do: "RETRIEVAL_QUERY"
  defp task_type(nil), do: nil

  defp bare_model("models/" <> model), do: model
  defp bare_model(model), do: model

  defp decode_vectors(entries) do
    entries
    |> Enum.with_index()
    |> Helpers.map_ok(fn {entry, index} -> decode_vector(entry, index) end)
  end

  defp decode_vector(%{"values" => values}, index) when is_list(values) and values != [] do
    if Enum.all?(values, &is_number/1) do
      {:ok, %Vector{values: Enum.map(values, &(&1 / 1)), index: index}}
    else
      {:error, invalid_response("embedding values must be numbers")}
    end
  end

  defp decode_vector(_entry, _index) do
    {:error, invalid_response("every embeddings entry needs a non-empty values list")}
  end

  defp decode_usage(%{"promptTokenCount" => count}) do
    %Usage{input_tokens: Helpers.token(count)}
  end

  defp decode_usage(_usage), do: nil

  defp validate_params(params), do: EmbeddingHelpers.validate_params(params, @codec)

  defp validate_provider_options(request, config) do
    Helpers.validate_option_keys(provider_options(request, config), @reserved_keys, @codec)
  end

  defp provider_options(request, config) do
    Helpers.alias_options(
      config.default_provider_options,
      request.provider_options,
      :gemini,
      :google
    )
  end

  defp invalid_response(message), do: EmbeddingHelpers.invalid_response(@codec, message)
end

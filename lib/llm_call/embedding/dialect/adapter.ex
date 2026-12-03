defmodule LlmCall.Embedding.Dialect.Adapter do
  @moduledoc """
  `use` for an embedding adapter.

  Injects the behaviour, the canonical aliases, the codec's name and namespaces,
  and the shared `validate_request/2` pipeline:

      use LlmCall.Embedding.Dialect.Adapter, codec: :openai_embeddings, namespaces: [:openai]

  The codec supplies `info/0`, `capabilities/2`, `encode_embedding/2`,
  `decode_embedding/2`, `decode_error/2`, `validate_params/1`, and
  `validate_provider_options/2`.

  `namespaces:` names the `provider_options` namespaces this codec reads. It is
  required: a namespace outside the list is a validation error, so a typo cannot
  silently drop the caller's options.

  The injected pipeline validates, in order: both option maps, the model, the
  codec's params, the codec's provider options, then the family fields through
  `validate_embedding_request/3`. The family fields live here rather than in each
  codec because they are properties of the family: a codec cannot forget to refuse
  a batch it cannot carry, or a `purpose` it cannot express.
  """

  alias LlmCall.Dialect.Helpers
  alias LlmCall.Embedding.{Capabilities, Request}
  alias LlmCall.Error

  defmacro __using__(opts) do
    codec = Keyword.fetch!(opts, :codec)
    namespaces = Keyword.fetch!(opts, :namespaces)

    quote do
      @behaviour LlmCall.Embedding.Codec

      alias LlmCall.{Codec, Config, EncodedRequest, Error, Usage}
      alias LlmCall.Dialect.Helpers
      alias LlmCall.Embedding.{Capabilities, Request, Response, Vector}

      @codec unquote(codec)
      @namespaces unquote(namespaces)

      @doc """
      Runs the shared embedding validation pipeline with the codec's own checks.
      """
      @impl true
      @spec validate_request(Request.t(), Config.t()) :: :ok | {:error, Error.t()}
      def validate_request(%Request{} = request, %Config{} = config) do
        with :ok <-
               Helpers.validate_option_map(
                 request.provider_options,
                 @codec,
                 "provider_options",
                 @namespaces
               ),
             :ok <-
               Helpers.validate_option_map(
                 config.default_provider_options,
                 @codec,
                 "default_provider_options",
                 @namespaces,
                 strict?: false
               ),
             :ok <- Helpers.validate_model(request.model, @codec),
             :ok <- validate_params(request.params),
             :ok <- validate_provider_options(request, config) do
          LlmCall.Embedding.Dialect.Adapter.validate_embedding_request(
            request,
            capabilities(request, config),
            @codec
          )
        end
      end
    end
  end

  @doc """
  Validates the family-level fields of a request against a codec's capabilities.

  The injected `validate_request/2` calls this last. `input` is one non-empty
  string or a non-empty list of non-empty strings, and a list of two or more must
  be one the codec declares it can batch, within its `max_batch` when it declares
  one. `purpose` is refused when the capabilities do not list it, and `dimensions`
  must be a positive integer before the capability question even applies, so a
  value a protocol cannot express never silently disappears.
  """
  @spec validate_embedding_request(Request.t(), Capabilities.t(), Helpers.codec()) ::
          :ok | {:error, Error.t()}
  def validate_embedding_request(%Request{} = request, %Capabilities{} = capabilities, codec) do
    with :ok <- validate_input(request.input, capabilities, codec),
         :ok <- validate_purpose(request.purpose, capabilities, codec) do
      validate_dimensions(request.dimensions, capabilities, codec)
    end
  end

  @spec validate_input(term(), Capabilities.t(), Helpers.codec()) :: :ok | {:error, Error.t()}
  defp validate_input("", _capabilities, codec),
    do: Helpers.error(codec, "input requires a non-empty string")

  defp validate_input(input, _capabilities, _codec) when is_binary(input), do: :ok

  defp validate_input(input, capabilities, codec) when is_list(input) do
    with :ok <- validate_input_entries(input, codec) do
      validate_batch(input, capabilities, codec)
    end
  end

  defp validate_input(_input, _capabilities, codec),
    do: Helpers.error(codec, "input must be a string or a list of non-empty strings")

  @spec validate_input_entries([term()], Helpers.codec()) :: :ok | {:error, Error.t()}
  defp validate_input_entries([], codec),
    do: Helpers.error(codec, "input requires at least one string")

  defp validate_input_entries(input, codec) do
    if Enum.all?(input, fn entry -> is_binary(entry) and entry != "" end),
      do: :ok,
      else: Helpers.error(codec, "input must be a string or a list of non-empty strings")
  end

  # One entry is one string: a codec that cannot batch still accepts `[text]`.
  @spec validate_batch([String.t()], Capabilities.t(), Helpers.codec()) ::
          :ok | {:error, Error.t()}
  defp validate_batch([_one], _capabilities, _codec), do: :ok

  defp validate_batch(input, %Capabilities{batch: false}, codec) do
    Helpers.error(codec, "input has #{length(input)} strings, but this codec does not batch")
  end

  defp validate_batch(_input, %Capabilities{batch: true, max_batch: nil}, _codec), do: :ok

  defp validate_batch(input, %Capabilities{batch: true, max_batch: max_batch}, codec) do
    if length(input) <= max_batch do
      :ok
    else
      Helpers.error(
        codec,
        "input has #{length(input)} strings, but at most #{max_batch} are supported"
      )
    end
  end

  @spec validate_purpose(term(), Capabilities.t(), Helpers.codec()) ::
          :ok | {:error, Error.t()}
  defp validate_purpose(nil, _capabilities, _codec), do: :ok

  defp validate_purpose(purpose, %Capabilities{purpose: supported}, codec) do
    if purpose in supported,
      do: :ok,
      else: Helpers.error(codec, "purpose #{inspect(purpose)} is not supported by this codec")
  end

  @spec validate_dimensions(term(), Capabilities.t(), Helpers.codec()) ::
          :ok | {:error, Error.t()}
  defp validate_dimensions(nil, _capabilities, _codec), do: :ok

  defp validate_dimensions(dimensions, %Capabilities{} = capabilities, codec)
       when is_integer(dimensions) and dimensions > 0 do
    if capabilities.dimensions do
      :ok
    else
      Helpers.error(codec, "dimensions is not supported by this codec")
    end
  end

  defp validate_dimensions(_dimensions, _capabilities, codec),
    do: Helpers.error(codec, "dimensions must be a positive integer")
end

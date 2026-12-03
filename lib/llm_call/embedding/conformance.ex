defmodule LlmCall.Embedding.Conformance do
  @moduledoc """
  Fixture-based assertions for embedding codec authors.

  Test support, not a runtime dependency. Every function returns `:ok` or raises
  an `ExUnit.AssertionError` naming the failed expectation.

      test "my embedding codec conforms" do
        Conformance.assert_info(MyCodec)
        Conformance.assert_encoded_request(MyCodec, request)
      end

  `assert_encoded_request/2` and `assert_decoded_response/4` take the codec's
  own fixtures: a request it accepts, and the provider payload that answers it.
  """

  import ExUnit.Assertions

  alias LlmCall.{Config, EncodedRequest, Error}
  alias LlmCall.Embedding.{Capabilities, Request, Response, Vector}

  @purposes [:document, :query]
  @dimensions_probe 256

  @doc "Asserts well-formed `info/0` metadata (see `LlmCall.Conformance`)."
  @spec assert_info(module()) :: :ok
  def assert_info(codec), do: LlmCall.Conformance.assert_info(codec)

  @doc """
  Asserts that `encode_embedding/2` builds a POST with a non-empty path, a map
  query, `{name, value}` string header pairs, no credential header, and a map
  body.

  `request` is one the codec accepts: a single input, which every embedding
  endpoint takes.
  """
  @spec assert_encoded_request(module(), Request.t()) :: :ok
  def assert_encoded_request(codec, %Request{} = request) do
    label = inspect(codec)

    case codec.encode_embedding(request, %Config{}) do
      {:ok, %EncodedRequest{} = encoded} ->
        assert encoded.method == :post,
               "#{label} must encode a POST, got: #{inspect(encoded.method)}"

        assert is_binary(encoded.path) and encoded.path != "",
               "#{label} encoded path must be a non-empty string, got: #{inspect(encoded.path)}"

        assert is_map(encoded.query),
               "#{label} encoded query must be a map, got: #{inspect(encoded.query)}"

        assert is_list(encoded.headers),
               "#{label} encoded headers must be a list, got: #{inspect(encoded.headers)}"

        for header <- encoded.headers do
          assert match?({name, value} when is_binary(name) and is_binary(value), header),
                 "#{label} encoded headers must be {name, value} string pairs, " <>
                   "got: #{inspect(header)}"
        end

        names = Enum.map(encoded.headers, fn {name, _value} -> String.downcase(name) end)

        for forbidden <- LlmCall.Conformance.credential_headers() do
          refute forbidden in names,
                 "#{label} encoded request contains a credential header #{inspect(forbidden)}"
        end

        assert is_map(encoded.body),
               "#{label} encoded body must be a map, got: #{inspect(encoded.body)}"

        :ok

      other ->
        flunk(
          "#{label}.encode_embedding/2 must return {:ok, %LlmCall.EncodedRequest{}} " <>
            "for a valid request, got: #{inspect(other)}"
        )
    end
  end

  @doc """
  Asserts that `decode_embedding/2` returns vectors in input order.

  `expected_values` is the fixture's vectors, in the order the request's inputs
  appear. Each decoded `Vector` must index `0..n-1`, hold floats, and carry the
  expected values. `usage`, when present, is a `LlmCall.Usage` whose counters are
  non-negative integers or `nil`.
  """
  @spec assert_decoded_response(module(), LlmCall.wire_value(), [[number()]], Config.t()) :: :ok
  def assert_decoded_response(codec, provider_payload, expected_values, %Config{} = config)
      when is_list(expected_values) do
    label = inspect(codec)

    case codec.decode_embedding(provider_payload, config) do
      {:ok, %Response{} = response} ->
        assert_response(response, expected_values, label)
        :ok

      other ->
        flunk(
          "#{label}.decode_embedding/2 must return {:ok, %LlmCall.Embedding.Response{}}, " <>
            "got: #{inspect(other)}"
        )
    end
  end

  defp assert_response(%Response{} = response, expected_values, label) do
    assert is_list(response.embeddings) and response.embeddings != [],
           "#{label} decoded response must carry at least one vector"

    assert is_nil(response.model) or is_binary(response.model),
           "#{label} decoded model must be a string or nil, got: #{inspect(response.model)}"

    LlmCall.Conformance.assert_usage(response.usage, label)

    decoded =
      Enum.map(response.embeddings, fn
        %Vector{values: values, index: index} ->
          assert is_integer(index) and index >= 0,
                 "#{label} Vector.index must be a non-negative integer, got: #{inspect(index)}"

          assert is_list(values) and values != [],
                 "#{label} Vector.values must be a non-empty list, got: #{inspect(values)}"

          Enum.each(values, fn value ->
            assert is_float(value),
                   "#{label} Vector.values must be floats, got: #{inspect(value)}"
          end)

          {index, values}

        other ->
          flunk(
            "#{label} decoded embeddings must contain %LlmCall.Embedding.Vector{}, " <>
              "got: #{inspect(other)}"
          )
      end)

    indexes = Enum.map(decoded, &elem(&1, 0))
    positions = Enum.to_list(0..(length(decoded) - 1))

    assert indexes == positions,
           "#{label} decoded vectors must be ordered by index from 0, " <>
             "got: #{inspect(indexes)}"

    values = Enum.map(decoded, &elem(&1, 1))
    expected = Enum.map(expected_values, fn vector -> Enum.map(vector, &(&1 / 1)) end)

    assert values == expected,
           "#{label} decoded values must be #{inspect(expected)}, got: #{inspect(values)}"

    :ok
  end

  @doc """
  Asserts that `decode_embedding/2` applies the `capture_raw` policy to
  `Response.raw`.

  `:none` drops the payload; `:response` and `:all` keep the term the provider
  sent.
  """
  @spec assert_capture_raw(module(), LlmCall.wire_value()) :: :ok
  def assert_capture_raw(codec, provider_payload) do
    label = inspect(codec)

    for {capture, expected} <- [none: nil, response: provider_payload, all: provider_payload] do
      case codec.decode_embedding(provider_payload, %Config{capture_raw: capture}) do
        {:ok, %Response{raw: raw}} ->
          assert raw == expected,
                 "#{label} raw must be #{inspect(expected)} with " <>
                   "capture_raw: #{inspect(capture)}, got: #{inspect(raw)}"

        other ->
          flunk(
            "#{label}.decode_embedding/2 must succeed with " <>
              "capture_raw: #{inspect(capture)}, got: #{inspect(other)}"
          )
      end
    end

    :ok
  end

  @doc """
  Checks that `capabilities/2` and the codec's `validate_request/2` agree.

  A declared purpose must be accepted and an undeclared one refused. A
  `dimensions: true` codec must accept a positive `dimensions`, and a `false`
  one must refuse it. A batching codec must accept two inputs — and, when it
  declares `max_batch`, refuse one more than that — while a non-batching one
  must refuse them. A single-element list is always accepted: it is one string.
  """
  @spec assert_capability_consistency(module(), Request.t(), Config.t()) :: :ok
  def assert_capability_consistency(codec, %Request{} = request, %Config{} = config) do
    label = inspect(codec)

    assert Code.ensure_loaded?(codec), "#{label} is not loaded"

    assert :ok == codec.validate_request(request, config),
           "#{label} rejects the conformance fixture request: #{inspect(request)}"

    capabilities = codec.capabilities(request, config)

    unless match?(%Capabilities{}, capabilities) do
      flunk(
        "#{label}.capabilities/2 must return %LlmCall.Embedding.Capabilities{}, " <>
          "got: #{inspect(capabilities)}"
      )
    end

    %Capabilities{
      purpose: purposes,
      dimensions: dimensions,
      batch: batch,
      max_batch: max_batch
    } = capabilities

    assert is_list(purposes) and Enum.all?(purposes, &(&1 in @purposes)),
           "#{label} purpose must be a list drawn from #{inspect(@purposes)}, " <>
             "got: #{inspect(purposes)}"

    check_purpose(codec, request, config, purposes)
    check_dimensions(codec, request, config, dimensions)
    check_batch(codec, request, config, batch, max_batch)

    :ok
  end

  defp check_purpose(codec, request, config, purposes) do
    for purpose <- purposes do
      assert :ok == codec.validate_request(%{request | purpose: purpose}, config),
             "#{inspect(codec)} declares purpose #{inspect(purpose)} but rejects it"
    end

    for purpose <- @purposes -- purposes do
      expect_rejection(
        codec,
        %{request | purpose: purpose},
        config,
        "declares purpose #{inspect(purposes)} but accepts purpose #{inspect(purpose)}"
      )
    end

    :ok
  end

  defp check_dimensions(codec, request, config, true) do
    assert :ok == codec.validate_request(%{request | dimensions: @dimensions_probe}, config),
           "#{inspect(codec)} declares dimensions: true but rejects " <>
             "dimensions: #{@dimensions_probe}"

    :ok
  end

  defp check_dimensions(codec, request, config, false) do
    expect_rejection(
      codec,
      %{request | dimensions: @dimensions_probe},
      config,
      "declares dimensions: false but accepts dimensions: #{@dimensions_probe}"
    )
  end

  defp check_dimensions(_codec, _request, _config, other) do
    flunk("Capabilities.dimensions must be a boolean, got: #{inspect(other)}")
  end

  defp check_batch(codec, request, config, batch, max_batch) do
    assert :ok == codec.validate_request(%{request | input: ["one"]}, config),
           "#{inspect(codec)} rejects a single-element list, which is one input"

    check_batch_size(codec, request, config, batch, max_batch)

    :ok
  end

  defp check_batch_size(codec, request, config, false, _max_batch) do
    expect_rejection(
      codec,
      %{request | input: ["a", "b"]},
      config,
      "declares batch: false but accepts a list of two inputs"
    )
  end

  defp check_batch_size(codec, request, config, true, nil) do
    assert :ok == codec.validate_request(%{request | input: ["a", "b"]}, config),
           "#{inspect(codec)} declares batch: true but rejects a list of two inputs"

    :ok
  end

  defp check_batch_size(codec, request, config, true, max_batch)
       when is_integer(max_batch) and max_batch > 0 do
    at_limit = List.duplicate("a", max_batch)

    assert :ok == codec.validate_request(%{request | input: at_limit}, config),
           "#{inspect(codec)} declares max_batch: #{max_batch} but rejects #{max_batch} inputs"

    expect_rejection(
      codec,
      %{request | input: at_limit ++ ["b"]},
      config,
      "declares max_batch: #{max_batch} but accepts #{max_batch + 1} inputs"
    )
  end

  defp check_batch_size(_codec, _request, _config, true, max_batch) do
    flunk("Capabilities.max_batch must be a positive integer or nil, got: #{inspect(max_batch)}")
  end

  defp check_batch_size(_codec, _request, _config, other, _max_batch) do
    flunk("Capabilities.batch must be a boolean, got: #{inspect(other)}")
  end

  defp expect_rejection(codec, request, config, message) do
    result = codec.validate_request(request, config)

    assert match?({:error, %Error{kind: :validation}}, result),
           "#{inspect(codec)} #{message}, got: #{inspect(result)}"
  end

  @doc """
  Asserts that `decode_error/2` maps a provider error body to a provider error.

  The result must be `%LlmCall.Error{kind: :provider}` with a non-empty message
  and no status or reason, which only the transport knows. `raw` follows
  `capture_raw`, like a successful decode.
  """
  @spec assert_decode_error(module(), LlmCall.wire_value(), Config.t()) :: :ok
  def assert_decode_error(codec, provider_payload, %Config{} = config) do
    label = inspect(codec)

    case codec.decode_error(provider_payload, config) do
      %Error{kind: :provider} = error ->
        LlmCall.Conformance.assert_error(error, label)

        assert_captured_error(
          codec,
          provider_payload,
          %{config | capture_raw: :none},
          nil,
          label
        )

        assert_captured_error(
          codec,
          provider_payload,
          %{config | capture_raw: :response},
          provider_payload,
          label
        )

        :ok

      %Error{} = error ->
        flunk("#{label}.decode_error/2 must report kind: :provider, got: #{inspect(error)}")

      other ->
        flunk("#{label}.decode_error/2 must return a %LlmCall.Error{}, got: #{inspect(other)}")
    end
  end

  defp assert_captured_error(codec, provider_payload, config, expected, label) do
    raw = codec.decode_error(provider_payload, config).raw

    assert raw == expected,
           "#{label}.decode_error/2 must keep raw: #{inspect(expected)} under " <>
             "capture_raw: #{inspect(config.capture_raw)}, got: #{inspect(raw)}"

    :ok
  end
end

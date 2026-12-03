defmodule LlmCall.Embedding.Dialect.Gemini.BatchEmbedContentsTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Config, EncodedRequest, Error, Usage}
  alias LlmCall.Embedding.{Capabilities, Request, Response}
  alias LlmCall.Embedding.Conformance
  alias LlmCall.Embedding.Dialect.Gemini.BatchEmbedContents

  defp request(overrides \\ []) do
    struct(%Request{model: "text-embedding-004", input: "hello"}, overrides)
  end

  defp entry(text) do
    %{
      "model" => "models/text-embedding-004",
      "content" => %{"parts" => [%{"text" => text}]}
    }
  end

  defp payload do
    %{
      "embeddings" => [
        %{"values" => [0.1, 0.2]},
        %{"values" => [0.3, 0.4]}
      ],
      "usageMetadata" => %{"promptTokenCount" => 8}
    }
  end

  defp error_payload do
    %{
      "error" => %{
        "code" => 400,
        "message" => "API key not valid. Please pass a valid API key.",
        "status" => "INVALID_ARGUMENT"
      }
    }
  end

  test "encodes a single input through batchEmbedContents" do
    assert {:ok, %EncodedRequest{} = encoded} =
             BatchEmbedContents.encode_embedding(request(), %Config{})

    assert encoded.method == :post
    assert encoded.body == %{"requests" => [entry("hello")]}
  end

  test "encodes a list as requests[] with models/<id> in each entry" do
    assert {:ok, %EncodedRequest{body: body}} =
             BatchEmbedContents.encode_embedding(request(input: ["a", "b"]), %Config{})

    assert body == %{"requests" => [entry("a"), entry("b")]}
  end

  test "the path uses the bare model id" do
    # `base_url` is the origin, so the codec owns the version segment: a path
    # without `/v1beta` answers 404 from the documented Gemini base URL.
    assert {:ok, %EncodedRequest{path: path}} =
             BatchEmbedContents.encode_embedding(request(), %Config{})

    assert path == "/v1beta/models/text-embedding-004:batchEmbedContents"
  end

  test "a models/-prefixed model produces the same wire request" do
    assert {:ok, prefixed} =
             BatchEmbedContents.encode_embedding(
               request(model: "models/text-embedding-004"),
               %Config{}
             )

    assert {:ok, bare} = BatchEmbedContents.encode_embedding(request(), %Config{})

    assert prefixed.path == bare.path
    assert prefixed.body == bare.body
  end

  test "purpose: :document becomes taskType RETRIEVAL_DOCUMENT" do
    assert {:ok, %EncodedRequest{body: body}} =
             BatchEmbedContents.encode_embedding(request(purpose: :document), %Config{})

    assert body == %{
             "requests" => [Map.put(entry("hello"), "taskType", "RETRIEVAL_DOCUMENT")]
           }
  end

  test "purpose: :query becomes taskType RETRIEVAL_QUERY" do
    assert {:ok, %EncodedRequest{body: body}} =
             BatchEmbedContents.encode_embedding(request(purpose: :query), %Config{})

    assert body == %{"requests" => [Map.put(entry("hello"), "taskType", "RETRIEVAL_QUERY")]}
  end

  test "purpose: nil sends no taskType" do
    assert {:ok, %EncodedRequest{body: %{"requests" => [encoded]}}} =
             BatchEmbedContents.encode_embedding(request(), %Config{})

    refute Map.has_key?(encoded, "taskType")
  end

  test "dimensions: becomes outputDimensionality" do
    assert {:ok, %EncodedRequest{body: body}} =
             BatchEmbedContents.encode_embedding(request(dimensions: 256), %Config{})

    assert body == %{"requests" => [Map.put(entry("hello"), "outputDimensionality", 256)]}
  end

  test "decodes embeddings[] into vectors in input order" do
    assert {:ok, %Response{embeddings: embeddings, model: nil}} =
             BatchEmbedContents.decode_embedding(payload(), %Config{})

    assert Enum.map(embeddings, & &1.index) == [0, 1]
    assert Enum.map(embeddings, & &1.values) == [[0.1, 0.2], [0.3, 0.4]]
  end

  test "decodes usageMetadata into LlmCall.Usage" do
    assert {:ok, %Response{usage: %Usage{} = usage}} =
             BatchEmbedContents.decode_embedding(payload(), %Config{})

    assert usage.input_tokens == 8
    assert usage.total_tokens == nil
    assert usage.output_tokens == nil
  end

  test "a payload without usageMetadata has no usage" do
    assert {:ok, %Response{usage: nil}} =
             BatchEmbedContents.decode_embedding(
               %{"embeddings" => [%{"values" => [0.1]}]},
               %Config{}
             )
  end

  test "an empty embeddings list names the empty embeddings list" do
    # The payload does have the key, so the message says what is wrong rather than
    # claiming the embedding data is absent.
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             BatchEmbedContents.decode_embedding(%{"embeddings" => []}, %Config{})

    assert message =~ "payload has an empty embeddings list"
  end

  test "a payload without embeddings is an invalid_response error" do
    for payload <- [
          %{},
          %{"embeddings" => []},
          %{"embeddings" => [%{"shape" => [1]}]},
          %{"embeddings" => [%{"values" => []}]},
          %{"embeddings" => [%{"values" => ["not-a-number"]}]}
        ] do
      assert {:error, %Error{kind: :invalid_response}} =
               BatchEmbedContents.decode_embedding(payload, %Config{})
    end
  end

  test "a provider error body maps through Helpers.decode_provider_error/5" do
    assert %Error{
             kind: :provider,
             message: "API key not valid. Please pass a valid API key.",
             code: "INVALID_ARGUMENT",
             retryable?: false,
             status: nil
           } = BatchEmbedContents.decode_error(error_payload(), %Config{})
  end

  test "a :google default reaches the body through the alias" do
    config = %Config{
      default_provider_options: %{google: %{"labels" => %{"team" => "config"}}}
    }

    assert {:ok, %EncodedRequest{body: body}} =
             BatchEmbedContents.encode_embedding(request(), config)

    assert body == %{
             "requests" => [entry("hello")],
             "labels" => %{"team" => "config"}
           }
  end

  test "provider_options cannot replace requests" do
    request = request(provider_options: %{gemini: %{"requests" => []}})

    assert {:error, %Error{kind: :validation, message: message}} =
             BatchEmbedContents.encode_embedding(request, %Config{})

    assert message =~ "requests"
  end

  test "the codec passes the embedding conformance suite" do
    assert %Capabilities{
             purpose: [:document, :query],
             dimensions: true,
             batch: true,
             max_batch: nil
           } =
             BatchEmbedContents.capabilities(request(), %Config{})

    assert :ok = Conformance.assert_info(BatchEmbedContents)
    assert :ok = Conformance.assert_encoded_request(BatchEmbedContents, request())

    assert :ok =
             Conformance.assert_decoded_response(
               BatchEmbedContents,
               payload(),
               [[0.1, 0.2], [0.3, 0.4]],
               %Config{}
             )

    assert :ok = Conformance.assert_capture_raw(BatchEmbedContents, payload())

    assert :ok =
             Conformance.assert_capability_consistency(BatchEmbedContents, request(), %Config{})

    assert :ok = Conformance.assert_decode_error(BatchEmbedContents, error_payload(), %Config{})
  end
end

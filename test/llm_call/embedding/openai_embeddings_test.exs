defmodule LlmCall.Embedding.Dialect.OpenAI.EmbeddingsTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Config, EncodedRequest, Error, Usage}
  alias LlmCall.Embedding.{Capabilities, Request, Response}
  alias LlmCall.Embedding.Conformance
  alias LlmCall.Embedding.Dialect.OpenAI.Embeddings

  defp request(overrides \\ []) do
    struct(%Request{model: "text-embedding-3-small", input: "hello"}, overrides)
  end

  defp payload do
    %{
      "object" => "list",
      "data" => [
        %{"object" => "embedding", "index" => 0, "embedding" => [0.1, 0.2]},
        %{"object" => "embedding", "index" => 1, "embedding" => [0.3, 0.4]}
      ],
      "model" => "text-embedding-3-small",
      "usage" => %{"prompt_tokens" => 8, "total_tokens" => 8}
    }
  end

  defp error_payload do
    %{
      "error" => %{
        "message" => "Incorrect API key provided",
        "type" => "invalid_request_error",
        "code" => "invalid_api_key"
      }
    }
  end

  test "encodes a single input" do
    assert {:ok, %EncodedRequest{} = encoded} =
             Embeddings.encode_embedding(request(), %Config{})

    assert encoded.method == :post
    assert encoded.path == "/v1/embeddings"
    assert encoded.body == %{"model" => "text-embedding-3-small", "input" => "hello"}
  end

  test "encodes a list input and dimensions" do
    assert {:ok, %EncodedRequest{} = encoded} =
             Embeddings.encode_embedding(request(input: ["a", "b"], dimensions: 256), %Config{})

    assert encoded.body == %{
             "model" => "text-embedding-3-small",
             "input" => ["a", "b"],
             "dimensions" => 256
           }
  end

  test "purpose: is refused, not dropped" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Embeddings.encode_embedding(request(purpose: :query), %Config{})

    assert message =~ "purpose"
  end

  test "decodes vectors in index order" do
    payload =
      Map.put(payload(), "data", [
        %{"index" => 1, "embedding" => [0.3, 0.4]},
        %{"index" => 0, "embedding" => [0.1, 0.2]}
      ])

    assert {:ok, %Response{embeddings: embeddings}} =
             Embeddings.decode_embedding(payload, %Config{})

    assert Enum.map(embeddings, & &1.index) == [0, 1]
    assert Enum.map(embeddings, & &1.values) == [[0.1, 0.2], [0.3, 0.4]]
  end

  test "a vector without index falls back to position" do
    payload =
      Map.put(payload(), "data", [
        %{"embedding" => [0.1, 0.2]},
        %{"embedding" => [0.3, 0.4]}
      ])

    assert {:ok, %Response{embeddings: embeddings}} =
             Embeddings.decode_embedding(payload, %Config{})

    assert Enum.map(embeddings, & &1.index) == [0, 1]
    assert Enum.map(embeddings, & &1.values) == [[0.1, 0.2], [0.3, 0.4]]
  end

  test "duplicate indexes are an invalid_response error" do
    payload =
      Map.put(payload(), "data", [
        %{"index" => 0, "embedding" => [0.1, 0.2]},
        %{"index" => 0, "embedding" => [0.3, 0.4]}
      ])

    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Embeddings.decode_embedding(payload, %Config{})

    assert message =~ "indexes"
  end

  test "an out-of-range index is an invalid_response error" do
    payload =
      Map.put(payload(), "data", [
        %{"index" => 0, "embedding" => [0.1, 0.2]},
        %{"index" => 7, "embedding" => [0.3, 0.4]}
      ])

    assert {:error, %Error{kind: :invalid_response}} =
             Embeddings.decode_embedding(payload, %Config{})
  end

  test "decodes usage into LlmCall.Usage for a plain string input" do
    assert {:ok, %Response{usage: %Usage{} = usage}} =
             Embeddings.decode_embedding(payload(), %Config{})

    assert usage.input_tokens == 8
    assert usage.total_tokens == 8
    assert usage.output_tokens == nil
    assert usage.cache_read_tokens == nil
    assert usage.cache_write_tokens == nil
    assert usage.reasoning_tokens == nil
  end

  test "captures raw only when configured" do
    payload = payload()

    for {capture, expected} <- [none: nil, response: payload, all: payload] do
      assert {:ok, %Response{raw: raw}} =
               Embeddings.decode_embedding(payload, %Config{capture_raw: capture})

      assert raw == expected
    end
  end

  test "decodes a provider error body" do
    assert %Error{kind: :provider, message: "Incorrect API key provided", code: "invalid_api_key"} =
             Embeddings.decode_error(error_payload(), %Config{})
  end

  test "an empty data list names the empty data list" do
    # The payload does have the key, so the message says what is wrong rather than
    # claiming the embedding data is absent.
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Embeddings.decode_embedding(%{"data" => []}, %Config{})

    assert message =~ "payload has an empty data list"
  end

  test "a payload that is not an embedding response is an invalid_response error" do
    for payload <- [%{}, %{"data" => []}, %{"data" => [%{"index" => 0}]}] do
      assert {:error, %Error{kind: :invalid_response}} =
               Embeddings.decode_embedding(payload, %Config{})
    end
  end

  test "an encoding_format other than float is refused" do
    request = request(provider_options: %{openai: %{"encoding_format" => "base64"}})

    assert {:error, %Error{kind: :validation, message: message}} =
             Embeddings.encode_embedding(request, %Config{})

    assert message =~ "encoding_format"
  end

  test "encoding_format: nil is omitted from the body and float is forwarded" do
    nil_request = request(provider_options: %{openai: %{"encoding_format" => nil}})

    assert {:ok, %EncodedRequest{body: body}} =
             Embeddings.encode_embedding(nil_request, %Config{})

    refute Map.has_key?(body, "encoding_format")

    float_request = request(provider_options: %{openai: %{"encoding_format" => "float"}})

    assert {:ok, %EncodedRequest{body: body}} =
             Embeddings.encode_embedding(float_request, %Config{})

    assert body["encoding_format"] == "float"
  end

  test "the codec passes the embedding conformance suite" do
    assert %Capabilities{purpose: [], dimensions: true, batch: true, max_batch: nil} =
             Embeddings.capabilities(request(), %Config{})

    assert :ok = Conformance.assert_info(Embeddings)
    assert :ok = Conformance.assert_encoded_request(Embeddings, request())

    assert :ok =
             Conformance.assert_decoded_response(
               Embeddings,
               payload(),
               [[0.1, 0.2], [0.3, 0.4]],
               %Config{}
             )

    assert :ok = Conformance.assert_capture_raw(Embeddings, payload())
    assert :ok = Conformance.assert_capability_consistency(Embeddings, request(), %Config{})
    assert :ok = Conformance.assert_decode_error(Embeddings, error_payload(), %Config{})
  end
end

defmodule LlmCall.Embedding.Dialect.Bedrock.InvokeModelTest do
  use ExUnit.Case, async: true

  alias LlmCall.{Config, EncodedRequest, Error, Usage}
  alias LlmCall.Embedding.{Capabilities, Request, Response, Vector}
  alias LlmCall.Embedding.Conformance
  alias LlmCall.Embedding.Dialect.Bedrock.InvokeModel

  @model "amazon.titan-embed-text-v2:0"

  defp request(overrides \\ []) do
    struct(%Request{model: @model, input: "hello"}, overrides)
  end

  defp payload do
    %{"embedding" => [0.1, 0.2, 0.3], "inputTextTokenCount" => 5}
  end

  defp error_payload do
    %{"message" => "The security token included in the request is invalid."}
  end

  test "encodes a single input as inputText" do
    assert {:ok, %EncodedRequest{} = encoded} =
             InvokeModel.encode_embedding(request(), %Config{})

    assert encoded.method == :post
    assert encoded.path == "/model/amazon.titan-embed-text-v2%3A0/invoke"
    # The transport signs the request from the provider's {:sigv4, ...} declaration,
    # so the codec adds no credential header of its own.
    assert encoded.headers == [{"content-type", "application/json"}]
    assert encoded.body == %{"inputText" => "hello"}
  end

  test "a model ARN keeps its slash inside one path segment" do
    arn = "arn:aws:bedrock:us-east-1:1:inference-profile/abc"

    assert {:ok, %EncodedRequest{path: path}} =
             InvokeModel.encode_embedding(request(model: arn), %Config{})

    assert path ==
             "/model/arn%3Aaws%3Abedrock%3Aus-east-1%3A1%3Ainference-profile%2Fabc/invoke"
  end

  test "a list input is refused: batch is false" do
    assert {:error, %Error{kind: :validation, message: message}} =
             InvokeModel.encode_embedding(request(input: ["a", "b"]), %Config{})

    assert message =~ "input has 2 strings"
    assert message =~ "does not batch"
  end

  test "input: [single] is accepted and becomes one inputText" do
    assert {:ok, %EncodedRequest{body: body}} =
             InvokeModel.encode_embedding(request(input: ["only"]), %Config{})

    assert body == %{"inputText" => "only"}
  end

  test "dimensions: is passed through" do
    assert {:ok, %EncodedRequest{body: body}} =
             InvokeModel.encode_embedding(request(dimensions: 512), %Config{})

    assert body == %{"inputText" => "hello", "dimensions" => 512}
  end

  test "a dimensions value Titan does not serve is the model's answer, not the codec's" do
    # Titan V2 serves 512 and 1024 only. Capabilities are protocol-level, and which
    # sizes a model offers is that model's answer, so the codec forwards the value
    # and Bedrock reports the error.
    assert {:ok, %EncodedRequest{body: body}} =
             InvokeModel.encode_embedding(request(dimensions: 768), %Config{})

    assert body["dimensions"] == 768
  end

  test "purpose: is refused, not dropped" do
    assert {:error, %Error{kind: :validation, message: message}} =
             InvokeModel.encode_embedding(request(purpose: :query), %Config{})

    assert message =~ "purpose"
  end

  test "params: are refused, not dropped" do
    assert {:error, %Error{kind: :validation, message: message}} =
             InvokeModel.encode_embedding(request(params: %{normalize: true}), %Config{})

    assert message =~ "normalize"
  end

  test "provider_options.bedrock merges at the top level and cannot replace inputText" do
    options = request(provider_options: %{bedrock: %{"normalize" => true}})

    assert {:ok, %EncodedRequest{body: body}} =
             InvokeModel.encode_embedding(options, %Config{})

    assert body == %{"inputText" => "hello", "normalize" => true}

    reserved = request(provider_options: %{bedrock: %{"inputText" => "override"}})

    assert {:error, %Error{kind: :validation, message: message}} =
             InvokeModel.encode_embedding(reserved, %Config{})

    assert message =~ "inputText"
  end

  test "decodes embedding[] and inputTextTokenCount into one vector and usage" do
    assert {:ok, %Response{} = response} = InvokeModel.decode_embedding(payload(), %Config{})

    assert [%Vector{index: 0, values: [0.1, 0.2, 0.3]}] = response.embeddings
    assert response.model == nil
    assert %Usage{input_tokens: 5, total_tokens: 5, output_tokens: nil} = response.usage
  end

  test "an empty embedding list names the empty values list" do
    # The payload does have the key, so the message says what is wrong rather than
    # claiming the embedding is absent.
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             InvokeModel.decode_embedding(%{"embedding" => []}, %Config{})

    assert message =~ "embedding needs a non-empty values list"
  end

  test "a non-list embedding is a list-of-numbers error, not a missing-embedding one" do
    # Titan V2 sends `embedding` as a base64 string whenever `embeddingTypes` is not
    # `["float"]`; this codec decodes only the numeric list, and says so.
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             InvokeModel.decode_embedding(%{"embedding" => "qK+9Pw=="}, %Config{})

    assert message =~ "embedding must be a list of numbers"
  end

  test "non-numeric embedding values are an invalid_response error" do
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             InvokeModel.decode_embedding(%{"embedding" => [0.1, "not-a-number"]}, %Config{})

    assert message =~ "embedding values must be numbers"
  end

  test "a payload with no embedding key is an invalid_response error" do
    for payload <- [%{}, %{"inputTextTokenCount" => 5}] do
      assert {:error, %Error{kind: :invalid_response, message: message}} =
               InvokeModel.decode_embedding(payload, %Config{})

      assert message =~ "payload has no embedding"
    end
  end

  test "a provider error body maps to %Error{} without reading headers" do
    # Bedrock names the error in `x-amzn-ErrorType`, a response header; a codec never
    # sees headers, so the decoded error claims no code rather than guessing one.
    assert %Error{
             kind: :provider,
             message: "The security token included in the request is invalid.",
             code: nil,
             status: nil,
             retryable?: false
           } = InvokeModel.decode_error(error_payload(), %Config{})
  end

  test "an error body that is not Bedrock's message shape is an invalid_response error" do
    assert %Error{kind: :invalid_response} =
             InvokeModel.decode_error(%{"Message" => "nope"}, %Config{})
  end

  test "the codec passes the embedding conformance suite" do
    assert %Capabilities{purpose: [], dimensions: true, batch: false, max_batch: nil} =
             InvokeModel.capabilities(request(), %Config{})

    assert :ok = Conformance.assert_info(InvokeModel)
    assert :ok = Conformance.assert_encoded_request(InvokeModel, request())

    assert :ok =
             Conformance.assert_decoded_response(
               InvokeModel,
               payload(),
               [[0.1, 0.2, 0.3]],
               %Config{}
             )

    assert :ok = Conformance.assert_capture_raw(InvokeModel, payload())
    assert :ok = Conformance.assert_capability_consistency(InvokeModel, request(), %Config{})
    assert :ok = Conformance.assert_decode_error(InvokeModel, error_payload(), %Config{})
  end
end

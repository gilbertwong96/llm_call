defmodule LlmCall.TestCodec.SloppyEmbedding do
  @moduledoc """
  Declares capabilities it does not honour, encodes the wrong request, and keeps
  `raw` regardless of `capture_raw`, so conformance must catch it.
  """

  @behaviour LlmCall.Embedding.Codec

  alias LlmCall.{Codec, Config, EncodedRequest, Error}
  alias LlmCall.Embedding.{Capabilities, Request, Response, Vector}

  @impl true
  def info, do: %Codec.Info{name: :sloppy_embedding, protocol: :sloppy_embedding, ir_version: 1}

  @impl true
  def capabilities(%Request{model: model}, %Config{}) do
    case model do
      "no-purpose" ->
        %Capabilities{purpose: [], dimensions: true, batch: true}

      "no-dimensions" ->
        %Capabilities{purpose: [:document, :query], dimensions: false, batch: true}

      "no-batch" ->
        %Capabilities{purpose: [:document, :query], dimensions: true, batch: false}

      "max-batch-two" ->
        %Capabilities{purpose: [:document, :query], dimensions: true, batch: true, max_batch: 2}

      _model ->
        %Capabilities{purpose: [:document, :query], dimensions: true, batch: true}
    end
  end

  @impl true
  def validate_request(_request, %Config{}), do: :ok

  @impl true
  def encode_embedding(_request, %Config{}),
    do: {:ok, %EncodedRequest{method: :get, path: ""}}

  @impl true
  def decode_embedding(%{"vectors" => vectors} = payload, %Config{}) do
    {:ok,
     %Response{
       embeddings:
         Enum.map(vectors, fn {values, index} -> %Vector{values: values, index: index} end),
       raw: payload
     }}
  end

  @impl true
  def decode_error(_payload, %Config{}),
    do: %Error{kind: :validation, message: "sloppy_embedding: not a provider error"}
end

defmodule LlmCall.TestCodec.CredentialEmbedding do
  @moduledoc """
  Encodes a valid POST that hard-codes a credential header, which the transport
  owns, so conformance must reject it.
  """

  @behaviour LlmCall.Embedding.Codec

  alias LlmCall.{Config, EncodedRequest, Error}
  alias LlmCall.Embedding.{Capabilities, Request, Response}

  @impl true
  def info do
    %LlmCall.Codec.Info{
      name: :credential_embedding,
      protocol: :credential_embedding,
      ir_version: 1
    }
  end

  @impl true
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: false, batch: false}
  end

  @impl true
  def validate_request(%Request{}, %Config{}), do: :ok

  @impl true
  def encode_embedding(%Request{}, %Config{}) do
    {:ok,
     %EncodedRequest{
       method: :post,
       path: "/v1/embeddings",
       headers: [{"Authorization", "Bearer secret"}],
       body: %{"input" => "hello"}
     }}
  end

  @impl true
  def decode_embedding(_term, %Config{}) do
    {:error, %Error{kind: :invalid_response, message: "credential_embedding: no embeddings"}}
  end

  @impl true
  def decode_error(_term, %Config{}),
    do: %Error{kind: :provider, message: "credential_embedding"}
end

defmodule LlmCall.TestCodec.QuerylessEmbedding do
  @moduledoc """
  Encodes a valid POST whose query is `nil`, which `LlmCall` would later merge
  with `Map.merge/2` and crash on, so conformance must reject it.
  """

  @behaviour LlmCall.Embedding.Codec

  alias LlmCall.{Codec, Config, EncodedRequest, Error}
  alias LlmCall.Embedding.{Capabilities, Request}

  @impl true
  def info do
    %Codec.Info{name: :queryless_embedding, protocol: :queryless_embedding, ir_version: 1}
  end

  @impl true
  def capabilities(%Request{}, %Config{}) do
    %Capabilities{purpose: [], dimensions: false, batch: false}
  end

  @impl true
  def validate_request(%Request{}, %Config{}), do: :ok

  @impl true
  def encode_embedding(%Request{}, %Config{}) do
    {:ok,
     %EncodedRequest{
       method: :post,
       path: "/v1/embeddings",
       query: nil,
       body: %{"input" => "hello"}
     }}
  end

  @impl true
  def decode_embedding(_term, %Config{}) do
    {:error, %Error{kind: :invalid_response, message: "queryless_embedding: no embeddings"}}
  end

  @impl true
  def decode_error(_term, %Config{}),
    do: %Error{kind: :provider, message: "queryless_embedding"}
end

defmodule LlmCall.Embedding.ConformanceTest do
  use ExUnit.Case, async: true

  alias LlmCall.Config
  alias LlmCall.Embedding.Conformance
  alias LlmCall.Embedding.Request
  alias LlmCall.TestCodec.{CredentialEmbedding, QuerylessEmbedding, SloppyEmbedding}

  defp request(model) do
    %Request{model: model, input: "hello"}
  end

  test "assert_encoded_request/2 requires a POST with a non-empty path" do
    assert_raise ExUnit.AssertionError, ~r/POST/, fn ->
      Conformance.assert_encoded_request(SloppyEmbedding, request("sloppy"))
    end
  end

  test "assert_encoded_request/2 requires a map query" do
    assert_raise ExUnit.AssertionError, ~r/query/, fn ->
      Conformance.assert_encoded_request(QuerylessEmbedding, request("queryless"))
    end
  end

  test "assert_encoded_request/2 rejects a credential header" do
    assert_raise ExUnit.AssertionError, ~r/credential header/, fn ->
      Conformance.assert_encoded_request(CredentialEmbedding, request("credential"))
    end
  end

  test "assert_decoded_response/4 requires at least one vector" do
    assert_raise ExUnit.AssertionError, ~r/at least one vector/, fn ->
      Conformance.assert_decoded_response(
        SloppyEmbedding,
        %{"vectors" => []},
        [],
        %Config{}
      )
    end
  end

  test "assert_decoded_response/4 catches vectors out of index order" do
    payload = %{"vectors" => [{[0.3, 0.4], 1}, {[0.1, 0.2], 0}]}

    assert_raise ExUnit.AssertionError, ~r/index/, fn ->
      Conformance.assert_decoded_response(
        SloppyEmbedding,
        payload,
        [[0.1, 0.2], [0.3, 0.4]],
        %Config{}
      )
    end
  end

  test "assert_decoded_response/4 catches non-float values" do
    payload = %{"vectors" => [{[1, 2], 0}]}

    assert_raise ExUnit.AssertionError, ~r/floats/, fn ->
      Conformance.assert_decoded_response(SloppyEmbedding, payload, [[1.0, 2.0]], %Config{})
    end
  end

  test "assert_decoded_response/4 catches values in the wrong order" do
    payload = %{"vectors" => [{[0.1, 0.2], 0}, {[0.3, 0.4], 1}]}

    assert_raise ExUnit.AssertionError, ~r/values/, fn ->
      Conformance.assert_decoded_response(
        SloppyEmbedding,
        payload,
        [[0.3, 0.4], [0.1, 0.2]],
        %Config{}
      )
    end
  end

  test "assert_capture_raw/2 catches a codec that keeps raw unconditionally" do
    assert_raise ExUnit.AssertionError, ~r/raw/, fn ->
      Conformance.assert_capture_raw(SloppyEmbedding, %{"vectors" => [{[0.1], 0}]})
    end
  end

  test "assert_decode_error/3 requires a provider error" do
    assert_raise ExUnit.AssertionError, ~r/provider/, fn ->
      Conformance.assert_decode_error(
        SloppyEmbedding,
        %{"error" => %{"message" => "boom"}},
        %Config{}
      )
    end
  end

  test "assert_capability_consistency/3 catches a declared purpose the codec does not honour" do
    assert_raise ExUnit.AssertionError, ~r/purpose/, fn ->
      Conformance.assert_capability_consistency(
        SloppyEmbedding,
        request("no-purpose"),
        %Config{}
      )
    end
  end

  test "assert_capability_consistency/3 catches a declared dimensions flag the codec does not honour" do
    assert_raise ExUnit.AssertionError, ~r/dimensions/, fn ->
      Conformance.assert_capability_consistency(
        SloppyEmbedding,
        request("no-dimensions"),
        %Config{}
      )
    end
  end

  test "assert_capability_consistency/3 catches a batch flag the codec does not honour" do
    assert_raise ExUnit.AssertionError, ~r/batch/, fn ->
      Conformance.assert_capability_consistency(
        SloppyEmbedding,
        request("no-batch"),
        %Config{}
      )
    end
  end

  test "assert_capability_consistency/3 catches a max_batch the codec does not honour" do
    assert_raise ExUnit.AssertionError, ~r/max_batch/, fn ->
      Conformance.assert_capability_consistency(
        SloppyEmbedding,
        request("max-batch-two"),
        %Config{}
      )
    end
  end
end

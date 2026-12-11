defmodule LlmCall.Dialect.GeminiInteractionsTest do
  use ExUnit.Case, async: true

  alias LlmCall.Dialect.Gemini.Interactions

  alias LlmCall.{
    Codec,
    Config,
    Content,
    Error,
    Message,
    Request
  }

  defp encode(request, config \\ %Config{}) do
    assert {:ok, encoded} = Interactions.encode_request(request, config)
    encoded
  end

  defp text_request(overrides \\ []) do
    struct(
      %Request{
        model: "gemini-4-hydrogen",
        messages: [%Message{role: :user, content: [%Content.Text{text: "Hello"}]}]
      },
      overrides
    )
  end

  test "info names the protocol and the wire version" do
    assert %Codec.Info{
             name: :gemini_interactions,
             protocol: :gemini_interactions,
             version: "v1beta",
             ir_version: 1
           } = Interactions.info()
  end

  test "the path is the quota-scoped interactions endpoint" do
    encoded = encode(text_request())

    assert "/v1beta/interactions:createPerUserQuota" == encoded.path
    assert :post == encoded.method
    assert %{} == encoded.query
  end

  test "streaming is a body flag and an accept header, and neither leaks into a plain call" do
    streamed = encode(struct(text_request(), stream: true))
    plain = encode(text_request())

    assert true == streamed.body["stream"]
    assert {"accept", "text/event-stream"} in streamed.headers

    assert false == plain.body["stream"]
    refute {"accept", "text/event-stream"} in plain.headers
    assert [{"content-type", "application/json"}] == plain.headers
  end

  test "an empty conversation is refused before a transport sees it" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.validate_request(struct(text_request(), messages: []), %Config{})

    assert message =~ "at least one message"
  end

  test "each wire key is refused as a provider option" do
    for key <- ~w(model store stream system_instruction tools generation_config input)a do
      assert {:error, %Error{kind: :validation}} =
               Interactions.validate_request(
                 struct(text_request(), provider_options: %{key => true}),
                 %Config{}
               )
    end
  end
end

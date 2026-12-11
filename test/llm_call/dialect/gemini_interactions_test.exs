defmodule LlmCall.Dialect.GeminiInteractionsTest do
  use ExUnit.Case, async: true

  alias LlmCall.Dialect.Gemini.Interactions

  alias LlmCall.{
    Codec,
    Config,
    Content,
    Error,
    Message,
    Request,
    ToolCall,
    ToolResult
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

  test "a user turn becomes one user_input step" do
    assert [%{"type" => "user_input", "content" => [%{"type" => "text", "text" => "Hello"}]}] =
             encode(text_request()).body["input"]
  end

  test "an image part keeps its media type and base64 data" do
    message = %Message{
      role: :user,
      content: [
        %Content.Text{text: "what is this"},
        %Content.Image{source: {:base64, "AAA"}, media_type: "image/png"}
      ]
    }

    assert [%{"content" => [_text, image]}] =
             encode(struct(text_request(), messages: [message])).body["input"]

    assert %{"type" => "image", "mime_type" => "image/png", "data" => "AAA"} = image
  end

  test "an assistant turn splits into thought, model_output and function_call steps" do
    thinking = %Content.Thinking{text: "thinking", signature: "sig"}
    text = %Content.Text{text: "answer"}

    call = %ToolCall{
      id: "call_1",
      name: "read",
      arguments: %{"path" => "a.txt"},
      raw_arguments: ~s({"path":"a.txt"})
    }

    message = %Message{role: :assistant, content: [thinking, text, call]}

    assert [thought, output, function_call] =
             encode(struct(text_request(), messages: [message])).body["input"]

    assert %{
             "type" => "thought",
             "signature" => "sig",
             "summary" => [%{"type" => "text", "text" => "thinking"}]
           } = thought

    assert %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "answer"}]} =
             output

    assert %{"type" => "function_call", "id" => "call_1", "name" => "read"} = function_call

    assert %{"arguments" => %{"path" => "a.txt"}} = function_call
  end

  test "a function_result carries call_id, name, result and is_error" do
    result = %ToolResult{call_id: "call_1", name: "read", content: "ok", is_error: false}

    assert [%{"type" => "function_result"} = step] =
             encode(struct(text_request(), messages: [%Message{role: :user, content: [result]}]))
             |> Map.fetch!(:body)
             |> Map.fetch!("input")

    assert %{
             "call_id" => "call_1",
             "name" => "read",
             "result" => "ok",
             "is_error" => false
           } = step
  end

  test "system becomes a string, and a list of text parts is joined" do
    assert "be brief" ==
             encode(struct(text_request(), system: "be brief")).body["system_instruction"]

    joined =
      encode(struct(text_request(), system: [%Content.Text{text: "a"}, %Content.Text{text: "b"}]))

    assert "a\nb" == joined.body["system_instruction"]
  end

  test "a system the endpoint cannot carry is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), system: [%Content.Raw{type: "block", data: %{}}]),
               %Config{}
             )
  end

  test "generation_config maps max_tokens and the four thinking levels" do
    for {effort, wire} <- [low: "low", medium: "medium", high: "high", xhigh: "xhigh"] do
      request =
        struct(text_request(),
          params: %{max_tokens: 65536},
          reasoning: %LlmCall.Reasoning{effort: effort},
          tool_choice: :auto
        )

      assert %{
               "max_output_tokens" => 65536,
               "thinking_level" => ^wire,
               "tool_choice" => "auto"
             } = encode(request).body["generation_config"]
    end
  end

  test "a summary request becomes thinking_summaries" do
    request = struct(text_request(), reasoning: %LlmCall.Reasoning{effort: :high, summary: :auto})

    assert %{"thinking_summaries" => "auto"} = encode(request).body["generation_config"]
  end

  test "no reasoning leaves thinking_level out rather than guessing one" do
    refute Map.has_key?(encode(text_request()).body["generation_config"], "thinking_level")
  end

  test "a thinking level outside the endpoint's union is refused" do
    for effort <- [:none, :minimal, :max] do
      request = struct(text_request(), reasoning: %LlmCall.Reasoning{effort: effort})

      assert {:error, %Error{kind: :validation}} =
               Interactions.validate_request(request, %Config{})
    end
  end

  test "an output shape the endpoint does not carry is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), output: :json_object),
               %Config{}
             )
  end

  test "a function_call without a signed thought is refused and names the option" do
    call = %ToolCall{id: "call_1", name: "read", arguments: %{}}
    message = %Message{role: :assistant, content: [call]}

    assert {:error, %Error{kind: :validation, message: message_text}} =
             Interactions.validate_request(struct(text_request(), messages: [message]), %Config{})

    assert message_text =~ "thought_signature: :skip"
  end

  test "thought_signature: :skip writes the validator sentinel" do
    call = %ToolCall{id: "call_1", name: "read", arguments: %{}}

    request =
      struct(text_request(),
        messages: [%Message{role: :assistant, content: [call]}],
        provider_options: %{thought_signature: :skip}
      )

    assert [sentinel, call_step] = encode(request).body["input"]

    assert %{"type" => "thought", "signature" => "skip_thought_signature_validator"} = sentinel
    assert %{"type" => "function_call"} = call_step
  end

  test "a replayed signed thought keeps its own signature even when :skip is allowed" do
    thinking = %Content.Thinking{text: "why", signature: "real-signature"}
    call = %ToolCall{id: "call_1", name: "read", arguments: %{}}

    message = %Message{role: :assistant, content: [thinking, call]}

    signed =
      encode(
        struct(text_request(),
          messages: [message],
          provider_options: %{thought_signature: :skip}
        )
      ).body["input"]

    assert [%{"signature" => "real-signature"}, _call] = signed
  end

  test "an empty signature does not satisfy the requirement" do
    thinking = %Content.Thinking{text: "why", signature: ""}
    call = %ToolCall{id: "call_1", name: "read", arguments: %{}}

    message = %Message{role: :assistant, content: [thinking, call]}

    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(struct(text_request(), messages: [message]), %Config{})
  end

  test "a function_result without a name is refused" do
    result = %ToolResult{call_id: "call_1", content: "ok"}

    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), messages: [%Message{role: :user, content: [result]}]),
               %Config{}
             )
  end

  test "an unknown thought_signature value is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), provider_options: %{thought_signature: :maybe}),
               %Config{}
             )
  end
end

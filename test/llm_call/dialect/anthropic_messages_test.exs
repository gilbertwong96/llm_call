defmodule LlmCall.Dialect.AnthropicMessagesTest do
  use ExUnit.Case, async: true

  alias LlmCall.Dialect.Anthropic.Messages

  alias LlmCall.{
    Config,
    Content,
    Error,
    Message,
    Reasoning,
    Request,
    ToolCall,
    ToolResult,
    ToolSpec
  }

  alias LlmCall.Fixtures.AnthropicMessages, as: Fx

  defp encode(request, config \\ %Config{}) do
    assert {:ok, encoded} = Messages.encode_request(request, config)
    encoded
  end

  defp text_request(overrides \\ []) do
    struct(
      %Request{
        model: "claude-sonnet-4-5",
        params: %{max_tokens: 1024},
        messages: [%Message{role: :user, content: [%Content.Text{text: "Hello"}]}]
      },
      overrides
    )
  end

  # `encode_source/2` cannot encode a provider URI, so the validator must not accept
  # one: it used to let any document source through and crash on the way out.
  test "a document with a source the codec cannot encode is refused" do
    file = %Content.File{
      source: {:uri, "s3://bucket/d.pdf"},
      media_type: "application/pdf",
      filename: "d.pdf"
    }

    request = text_request(messages: [%Message{role: :user, content: [file]}])

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(request, %Config{})

    assert message =~ "document source"
  end

  # §8.2: Anthropic's `input` is an object, so a fragment that did not decode cannot
  # be written. The documented behaviour is `%{}`, not a rejected replay.
  test "images and files in an assistant turn are refused locally" do
    for part <- [
          %Content.Image{source: {:url, "https://example.test/a.png"}},
          %Content.File{source: {:base64, "AA=="}, media_type: "application/pdf"}
        ] do
      request =
        text_request(messages: [%Message{role: :assistant, content: [part]}])

      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(request, %Config{})

      assert message =~ "belong to user messages"
    end
  end

  test "an empty text block nested in a tool_result is refused" do
    request =
      text_request(
        messages: [
          %Message{role: :user, content: [%Content.Text{text: "hi"}]},
          %Message{
            role: :assistant,
            content: [%ToolCall{id: "c1", name: "f", arguments: %{}}]
          },
          %Message{
            role: :user,
            content: [%ToolResult{call_id: "c1", content: [%Content.Text{text: "  "}]}]
          }
        ]
      )

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(request, %Config{})

    assert message =~ "non-whitespace"
  end

  test "a replay whose arguments did not decode renders as an empty input" do
    call = %ToolCall{
      id: "call_1",
      name: "get_weather",
      raw_arguments: ~s({"city":),
      arguments_error: {:invalid_json, "tool arguments are not valid JSON"}
    }

    body =
      text_request(
        messages: [
          %Message{role: :user, content: [%Content.Text{text: "hi"}]},
          %Message{role: :assistant, content: [call]}
        ]
      )
      |> encode()
      |> Map.fetch!(:body)

    assert [%{"type" => "tool_use", "id" => "call_1", "input" => %{}}] =
             body["messages"] |> Enum.at(1) |> Map.fetch!("content")
  end

  test "info/0 carries the Anthropic API version" do
    assert %LlmCall.Codec.Info{
             name: :anthropic_messages,
             protocol: :anthropic_messages,
             version: "2026-10-21",
             ir_version: 1
           } = Messages.info()
  end

  test "encodes a minimal text request with the required headers" do
    encoded = encode(text_request())
    assert encoded.path == "/v1/messages"
    assert encoded.query == %{}

    assert encoded.headers == [
             {"content-type", "application/json"},
             {"anthropic-version", "2026-10-21"}
           ]

    assert encoded.body == %{
             "model" => "claude-sonnet-4-5",
             "max_tokens" => 1024,
             "messages" => [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "Hello"}]}
             ]
           }
  end

  test "system is top-level and accepts a string or text blocks" do
    assert encode(text_request(system: "Be terse.")).body["system"] == "Be terse."

    assert encode(text_request(system: [%Content.Text{text: "Be terse."}])).body["system"] ==
             [%{"type" => "text", "text" => "Be terse."}]
  end

  test "tool calls and tool results map to tool_use and tool_result blocks" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "weather?"}]},
      %Message{
        role: :assistant,
        content: [%ToolCall{id: "toolu_1", name: "get_weather", arguments: %{"city" => "Oslo"}}]
      },
      %Message{
        role: :user,
        content: [
          %ToolResult{
            call_id: "toolu_1",
            name: "get_weather",
            content: [%Content.Text{text: "Sunny"}],
            is_error: true
          }
        ]
      }
    ]

    body = encode(text_request(messages: messages)).body

    assert Enum.at(body["messages"], 1) == %{
             "role" => "assistant",
             "content" => [
               %{
                 "type" => "tool_use",
                 "id" => "toolu_1",
                 "name" => "get_weather",
                 "input" => %{"city" => "Oslo"}
               }
             ]
           }

    assert Enum.at(body["messages"], 2) == %{
             "role" => "user",
             "content" => [
               %{
                 "type" => "tool_result",
                 "tool_use_id" => "toolu_1",
                 "content" => [%{"type" => "text", "text" => "Sunny"}],
                 "is_error" => true
               }
             ]
           }
  end

  test "tool result with string content sends the string" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "weather?"}]},
      %Message{
        role: :assistant,
        content: [%LlmCall.ToolCall{id: "t1", name: "get_weather", arguments: %{}}]
      },
      %Message{role: :user, content: [%ToolResult{call_id: "t1", content: "Sunny"}]}
    ]

    assert encode(text_request(messages: messages)).body["messages"]
           |> Enum.at(2)
           |> Map.fetch!("content") == [
             %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "Sunny"}
           ]
  end

  test "a text block must be non-empty and contain a non-whitespace character" do
    # Verbatim Anthropic messages: "text content blocks must be non-empty" and
    # "... must contain non-whitespace text". A response can carry an empty text
    # block, so replaying that history is a live path.
    for text <- ["", "   ", "\n\t"] do
      messages = [%Message{role: :user, content: [%Content.Text{text: text}]}]

      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.encode_request(text_request(messages: messages), %Config{})

      assert message =~ "messages: text content blocks must"
    end

    # A sibling block does not excuse an empty one.
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "hi"}, %Content.Text{text: ""}]}
    ]

    assert {:error, %Error{message: message}} =
             Messages.encode_request(text_request(messages: messages), %Config{})

    assert message =~ "messages: text content blocks"

    # Non-text parts and a normal block still pass.
    assert {:ok, _} =
             Messages.encode_request(
               text_request(
                 messages: [
                   %Message{role: :user, content: [%Content.Text{text: "hi"}]}
                 ]
               ),
               %Config{}
             )

    assert {:ok, _} =
             Messages.encode_request(
               text_request(
                 messages: [
                   %Message{
                     role: :user,
                     content: [%Content.Image{source: {:url, "https://example.test/a.png"}}]
                   }
                 ]
               ),
               %Config{}
             )
  end

  test "a whitespace-only system prompt is rejected, in both shapes" do
    for system <- ["", "   ", "\n\t", [%Content.Text{text: ""}], [%Content.Text{text: "   "}]] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.encode_request(text_request(system: system), %Config{})

      assert message =~ "system: text content blocks must contain non-whitespace text"
    end

    assert {:ok, _} = Messages.encode_request(text_request(system: "be brief"), %Config{})
    assert {:ok, _} = Messages.encode_request(text_request(system: nil), %Config{})

    assert {:ok, _} =
             Messages.encode_request(
               text_request(system: [%Content.Text{text: "be brief"}]),
               %Config{}
             )
  end

  test "a tool_result must come first in the message that answers a call" do
    call_turn = %Message{
      role: :assistant,
      content: [%LlmCall.ToolCall{id: "t1", name: "get_weather", arguments: %{}}]
    }

    opening = %Message{role: :user, content: [%Content.Text{text: "weather?"}]}
    result = %ToolResult{call_id: "t1", content: "Sunny"}
    text = %Content.Text{text: "thanks"}

    # Result first, text after: accepted, and the text stays after it.
    ok_messages = [opening, call_turn, %Message{role: :user, content: [result, text]}]

    assert {:ok, encoded} =
             Messages.encode_request(text_request(messages: ok_messages), %Config{})

    assert encoded.body["messages"] |> Enum.at(2) |> Map.fetch!("content") == [
             %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "Sunny"},
             %{"type" => "text", "text" => "thanks"}
           ]

    # Text before the result is what Anthropic rejects.
    for content <- [[text, result], [text, result, %Content.Text{text: "again"}]] do
      messages = [opening, call_turn, %Message{role: :user, content: content}]

      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.encode_request(text_request(messages: messages), %Config{})

      assert message =~ "requires every tool_result first"
    end
  end

  test "tools map to name/description/input_schema and tool_choice to the Anthropic union" do
    tools = [
      %ToolSpec{
        name: "get_weather",
        description: "Get weather",
        parameters: %{"type" => "object"}
      }
    ]

    body = encode(text_request(tools: tools, tool_choice: :required)).body

    assert body["tools"] == [
             %{
               "name" => "get_weather",
               "description" => "Get weather",
               "input_schema" => %{"type" => "object"}
             }
           ]

    assert body["tool_choice"] == %{"type" => "any"}

    assert encode(text_request(tools: tools, tool_choice: {:tool, "get_weather"})).body[
             "tool_choice"
           ] == %{"type" => "tool", "name" => "get_weather"}

    assert encode(text_request(tools: tools, tool_choice: :none)).body["tool_choice"] == %{
             "type" => "none"
           }

    assert encode(text_request(tools: tools, tool_choice: :auto)).body["tool_choice"] == %{
             "type" => "auto"
           }
  end

  test "sampling params map to native fields" do
    body =
      encode(
        text_request(
          params: %{max_tokens: 64, temperature: 0.2, top_p: 0.9, top_k: 40, stop: ["END"]}
        )
      ).body

    assert body["max_tokens"] == 64
    assert body["temperature"] == 0.2
    assert body["top_p"] == 0.9
    assert body["top_k"] == 40
    assert body["stop_sequences"] == ["END"]
  end

  test "the thinking budget is validated against the documented bounds" do
    for budget <- [512, 1024] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(
                 text_request(
                   params: %{max_tokens: 1024},
                   reasoning: %Reasoning{budget_tokens: budget}
                 ),
                 %Config{}
               )

      assert is_binary(message)
    end

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(
                 params: %{max_tokens: 1024},
                 reasoning: %Reasoning{budget_tokens: 1023}
               ),
               %Config{}
             )

    assert message =~ "at least 1024"

    assert :ok =
             Messages.validate_request(
               text_request(
                 params: %{max_tokens: 2048},
                 reasoning: %Reasoning{budget_tokens: 1024}
               ),
               %Config{}
             )
  end

  test "thinking budget and disabled effort map to the thinking field" do
    assert encode(
             text_request(reasoning: %Reasoning{budget_tokens: 2048}, params: %{max_tokens: 4096})
           ).body[
             "thinking"
           ] == %{"type" => "enabled", "budget_tokens" => 2048}

    assert encode(text_request(reasoning: %Reasoning{effort: :none})).body["thinking"] == %{
             "type" => "disabled"
           }

    assert {:error, %Error{kind: :validation}} =
             Messages.encode_request(
               text_request(reasoning: %Reasoning{effort: :high}),
               %Config{}
             )

    assert {:error, %Error{kind: :validation}} =
             Messages.encode_request(
               text_request(reasoning: %Reasoning{summary: :auto}),
               %Config{}
             )
  end

  test "images and documents map to their Anthropic sources" do
    messages = [
      %Message{
        role: :user,
        content: [
          %Content.Image{source: {:base64, "AAA"}, media_type: "image/png"},
          %Content.Image{source: {:url, "https://example.com/a.png"}, media_type: "image/png"},
          %Content.File{
            source: {:base64, "PDF"},
            media_type: "application/pdf",
            filename: "a.pdf"
          }
        ]
      }
    ]

    assert encode(text_request(messages: messages)).body["messages"]
           |> hd()
           |> Map.fetch!("content") == [
             %{
               "type" => "image",
               "source" => %{"type" => "base64", "media_type" => "image/png", "data" => "AAA"}
             },
             %{
               "type" => "image",
               "source" => %{"type" => "url", "url" => "https://example.com/a.png"}
             },
             %{
               "type" => "document",
               "source" => %{
                 "type" => "base64",
                 "media_type" => "application/pdf",
                 "data" => "PDF"
               },
               "title" => "a.pdf"
             }
           ]
  end

  test "thinking blocks round-trip and require a signature" do
    messages = [
      %Message{
        role: :assistant,
        content: [%Content.Thinking{text: "hmm", signature: "sig"}, %Content.Text{text: "hi"}]
      }
    ]

    assert encode(text_request(messages: messages)).body["messages"]
           |> hd()
           |> Map.fetch!("content")
           |> hd() == %{"type" => "thinking", "thinking" => "hmm", "signature" => "sig"}

    no_signature = [%Message{role: :assistant, content: [%Content.Thinking{text: "hmm"}]}]

    assert {:error, %Error{kind: :validation}} =
             Messages.encode_request(text_request(messages: no_signature), %Config{})
  end

  test "known native provider options are type-checked" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(provider_options: %{anthropic: %{"metadata" => "user"}}),
               %Config{}
             )

    assert message =~ "metadata"

    assert :ok ==
             Messages.validate_request(
               text_request(provider_options: %{anthropic: %{"metadata" => %{"user_id" => "u"}}}),
               %Config{}
             )
  end

  test "provider_options are merged but reserved keys are rejected" do
    assert encode(
             text_request(provider_options: %{anthropic: %{"metadata" => %{"user_id" => "u1"}}})
           ).body[
             "metadata"
           ] == %{"user_id" => "u1"}

    assert {:error, %Error{kind: :validation}} =
             Messages.encode_request(
               text_request(provider_options: %{anthropic: %{"messages" => []}}),
               %Config{}
             )
  end

  test "reasoning provider_options deep-merge keep canonical fields" do
    body =
      encode(
        text_request(
          params: %{max_tokens: 2048},
          reasoning: %Reasoning{
            budget_tokens: 1024,
            provider_options: %{"display" => "omitted"}
          }
        )
      ).body

    assert body["thinking"] == %{
             "type" => "enabled",
             "budget_tokens" => 1024,
             "display" => "omitted"
           }
  end

  test "only native tool-choice keys pass through, and canonical ones are reserved" do
    request =
      text_request(
        tools: [%ToolSpec{name: "f", parameters: %{"type" => "object"}}],
        tool_choice: :required,
        provider_options: %{anthropic: %{"tool_choice" => %{"disable_parallel_tool_use" => true}}}
      )

    assert encode(request).body["tool_choice"] == %{
             "type" => "any",
             "disable_parallel_tool_use" => true
           }

    for choice <- [%{"type" => "none"}, %{"name" => "g"}] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(
                 text_request(
                   tools: [%ToolSpec{name: "f", parameters: %{"type" => "object"}}],
                   provider_options: %{anthropic: %{"tool_choice" => choice}}
                 ),
                 %Config{}
               )

      assert message =~ "canonical field"
    end

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(provider_options: %{anthropic: %{"thinking" => %{}}}),
               %Config{}
             )

    assert message =~ "canonical field"

    tools = [
      %ToolSpec{
        name: "f",
        parameters: %{"type" => "object"},
        provider_options: %{"name" => "shadow"}
      }
    ]

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(text_request(tools: tools), %Config{})

    assert message =~ "canonical field"
  end

  test "a streaming request asks the API for SSE" do
    assert encode(text_request(stream: true, params: %{max_tokens: 16})).body["stream"] == true
    refute Map.has_key?(encode(text_request(params: %{max_tokens: 16})).body, "stream")

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(provider_options: %{anthropic: %{"stream" => true}}),
               %Config{}
             )

    assert message =~ "canonical field"
  end

  test "reasoning provider_options cannot replace the canonical thinking budget" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(
                 params: %{max_tokens: 2048},
                 reasoning: %Reasoning{
                   budget_tokens: 1024,
                   provider_options: %{"budget_tokens" => 5}
                 }
               ),
               %Config{}
             )

    assert message =~ "canonical field"
  end

  test "a present but nil namespace is a typed error" do
    assert {:error, %Error{kind: :validation}} =
             Messages.validate_request(
               text_request(provider_options: %{anthropic: nil}),
               %Config{}
             )

    assert :ok ==
             Messages.validate_request(text_request(), %Config{
               default_provider_options: %{anthropic: %{}, openai: %{"logprobs" => true}}
             })
  end

  test "the configured JSON module decodes tool-call raw arguments" do
    messages = [
      %Message{
        role: :assistant,
        content: [%ToolCall{id: "c1", name: "f", raw_arguments: ~s(MARKER:{"city":"Oslo"})}]
      }
    ]

    body = encode(text_request(messages: messages), %Config{json: LlmCall.MarkerJSON}).body

    assert [%{"input" => %{"city" => "Oslo"}}] = hd(body["messages"])["content"]
  end

  test "hosted tools carry the callable name the provider requires" do
    tools = [
      %ToolSpec{kind: :builtin, name: "web_search_20250305", provider_options: %{"max_uses" => 5}}
    ]

    body = encode(text_request(tools: tools)).body

    assert body["tools"] == [
             %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 5}
           ]

    overridden = [
      %ToolSpec{
        kind: :builtin,
        name: "web_search_20250305",
        provider_options: %{"name" => "search"}
      }
    ]

    assert [tool] = encode(text_request(tools: overridden)).body["tools"]
    assert tool["name"] == "search"

    undated = [%ToolSpec{kind: :builtin, name: "web_search"}]
    assert [%{"type" => "web_search"}] = encode(text_request(tools: undated)).body["tools"]
  end

  test "hosted tools pass through as their provider type" do
    tools = [
      %ToolSpec{kind: :builtin, name: "web_search_20250305", provider_options: %{"max_uses" => 5}}
    ]

    body = encode(text_request(tools: tools)).body

    assert body["tools"] == [
             %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 5}
           ]

    assert {:error, %Error{kind: :validation}} =
             Messages.validate_request(
               text_request(
                 tools: [%ToolSpec{kind: :builtin, name: "web_search", parameters: %{}}]
               ),
               %Config{}
             )

    assert {:error, %Error{kind: :validation}} =
             Messages.validate_request(
               text_request(tools: [%ToolSpec{kind: :builtin, name: "web_search", strict: true}]),
               %Config{}
             )

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(
               text_request(
                 tools: [
                   %ToolSpec{
                     kind: :builtin,
                     name: "web_search",
                     provider_options: %{"type" => "custom"}
                   }
                 ]
               ),
               %Config{}
             )

    assert message =~ "canonical field"
  end

  test "the provider_options container and envelope keys are validated" do
    for options <- [nil, "not-a-map"] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(text_request(provider_options: options), %Config{})

      assert message =~ "provider_options must be a map"
    end

    for key <- ["model", "messages", "stream"] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(
                 text_request(provider_options: %{anthropic: %{key => 1}}),
                 %Config{}
               )

      assert message =~ "canonical field"
    end

    assert :ok ==
             Messages.validate_request(
               text_request(provider_options: %{anthropic: %{"max_tokens" => 1}}),
               %Config{}
             )

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(text_request(), %Config{
               default_provider_options: %{anthropic: %{"max_tokens" => 1}}
             })

    assert message =~ "canonical field"
  end

  test "thinking blocks in user turns are rejected" do
    request =
      text_request(
        messages: [
          %Message{role: :user, content: [%Content.Thinking{text: "hmm", signature: "sig"}]}
        ]
      )

    assert {:error, %Error{kind: :validation, message: message}} =
             Messages.validate_request(request, %Config{})

    assert message =~ "thinking content belongs to assistant messages"
  end

  test "unsupported canonical values are validation errors, never silent drops" do
    cases = [
      text_request(params: %{seed: 1}),
      text_request(params: %{}),
      text_request(output: :json_object),
      text_request(output: {:json_schema, "x", %{}, nil}),
      text_request(tools: [%ToolSpec{name: "f"}], tool_choice: {:allowed, ["f"]}),
      text_request(params: %{max_tokens: nil, top_k: nil}),
      text_request(messages: [%Message{role: :assistant, content: []}]),
      text_request(
        messages: [%Message{role: :user, content: [%Content.Image{source: {:file_id, "f"}}]}]
      ),
      text_request(
        messages: [%Message{role: :user, content: [%Content.Image{source: {:base64, "AAA"}}]}]
      ),
      text_request(messages: [%Message{role: :user, content: [%ToolResult{content: "x"}]}]),
      text_request(system: [%Content.Image{source: {:url, "u"}}]),
      %Request{model: "x", params: %{max_tokens: 1}, messages: []}
    ]

    for request <- cases do
      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(request, %Config{})

      assert is_binary(message)
      assert {:error, %Error{kind: :validation}} = Messages.encode_request(request, %Config{})
    end
  end

  defp stream_state(config \\ %Config{}) do
    assert {:ok, state} = Messages.init_stream(text_request(stream: true), config)
    state
  end

  defp run_stream(events, config \\ %Config{}) do
    Enum.reduce(events, {stream_state(config), []}, fn event, {state, acc} ->
      {:ok, new_events, state} = Messages.decode_stream_event(event, config, state)
      {state, acc ++ new_events}
    end)
  end

  describe "decode" do
    test "decodes text, thinking and tool_use blocks with usage" do
      assert {:ok, response} = Messages.decode_response(Fx.text_response(), %Config{})
      assert response.id == "msg_123"
      assert response.model == "claude-sonnet-4-5"
      assert response.stop_reason == :end_turn
      assert LlmCall.Response.text(response) == "Hello"

      assert response.usage == %LlmCall.Usage{
               input_tokens: 12,
               output_tokens: 5,
               total_tokens: 27,
               cache_read_tokens: 3,
               cache_write_tokens: 7,
               reasoning_tokens: nil
             }
    end

    test "decodes tool_use blocks into ToolCall values with a decoded input map" do
      {:ok, response} = Messages.decode_response(Fx.tool_response(), %Config{})
      assert response.stop_reason == :tool_calls

      assert [
               %ToolCall{
                 id: "toolu_1",
                 name: "get_weather",
                 arguments: %{"city" => "Oslo"},
                 raw_arguments: nil,
                 arguments_error: nil
               }
             ] = LlmCall.Response.tool_calls(response)
    end

    test "thinking and unknown blocks are preserved" do
      {:ok, response} = Messages.decode_response(Fx.mixed_response(), %Config{})

      assert [
               %Content.Thinking{text: "step", signature: "sig"},
               %Content.Text{text: "Hi"},
               %Content.Raw{type: "redacted_thinking"}
             ] = response.content
    end

    test "capture_raw :response keeps the payload and stop_reason mapping covers every value" do
      payload = Fx.text_response()

      assert {:ok, %{raw: ^payload}} =
               Messages.decode_response(payload, %Config{capture_raw: :response})

      for {wire, canonical} <- [
            {"end_turn", :end_turn},
            {"max_tokens", :max_tokens},
            {"stop_sequence", :stop_sequence},
            {"tool_use", :tool_calls},
            {"refusal", :content_filter},
            {"pause_turn", :unknown}
          ] do
        assert {:ok, %{stop_reason: ^canonical}} =
                 Messages.decode_response(Fx.response_with_stop(wire), %Config{})
      end
    end

    test "invalid payloads are invalid_response errors" do
      assert {:error, %Error{kind: :invalid_response}} =
               Messages.decode_response(%{"nope" => 1}, %Config{})

      assert {:error, %Error{kind: :invalid_response}} =
               Messages.decode_response(%{"content" => "text"}, %Config{})
    end

    test "decode_error/2 normalizes the provider envelope" do
      payload = Fx.error_payload()

      assert %Error{
               kind: :provider,
               message: "Overloaded",
               code: "overloaded_error",
               retryable?: true,
               raw: ^payload
             } = Messages.decode_error(payload, %Config{capture_raw: :response})

      assert %Error{kind: :provider, raw: nil} =
               Messages.decode_error(payload, %Config{capture_raw: :none})

      unknown = %{"weird" => 1}

      assert %Error{kind: :invalid_response, raw: ^unknown} =
               Messages.decode_error(unknown, %Config{capture_raw: :response})

      assert %Error{kind: :invalid_response, raw: nil} =
               Messages.decode_error(unknown, %Config{capture_raw: :none})
    end

    test "capabilities/2 declares the Anthropic surface" do
      caps = Messages.capabilities(text_request(), %Config{})

      assert %LlmCall.Capabilities{
               tools: true,
               parallel_tool_calls: true,
               tool_choice: true,
               structured_output: :none,
               image_input: %LlmCall.Capabilities.Input{inline: true, url: true},
               file_input: %LlmCall.Capabilities.Input{inline: true, url: true, file: true},
               streaming_tool_calls: true,
               prompt_cache: true,
               stateful: false,
               streaming: true
             } = caps

      assert %LlmCall.Reasoning.Capabilities{
               supported: true,
               budget_tokens: true,
               adaptive: true,
               efforts: [:none],
               summary: []
             } = caps.reasoning
    end
  end

  describe "stream" do
    test "message_start carries the response id and model" do
      {_state, events} = run_stream(Fx.text_stream())

      assert Enum.at(events, 0).delta == %LlmCall.StreamDelta.MessageStart{
               id: "msg_1",
               model: "claude-sonnet-4-5"
             }
    end

    test "text stream emits start, deltas, message delta and stop" do
      {_state, events} = run_stream(Fx.text_stream())

      assert Enum.map(events, & &1.type) == [
               :message_start,
               :content_start,
               :text_delta,
               :text_delta,
               :content_stop,
               :message_delta,
               :message_stop
             ]

      assert Enum.map(Enum.filter(events, &(&1.type == :text_delta)), & &1.delta.text) == [
               "Hel",
               "lo"
             ]

      assert %LlmCall.StreamDelta.MessageDelta{
               stop_reason: :end_turn,
               usage: %LlmCall.Usage{output_tokens: 5, input_tokens: 12}
             } = Enum.at(events, 5).delta
    end

    test "a later usage delta keeps fields it omits" do
      chunks = [
        Fx.message_start(),
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{"cache_read_input_tokens" => 2}
        },
        %{"type" => "message_stop"}
      ]

      {_state, events} = run_stream(chunks)

      assert %LlmCall.StreamDelta.MessageDelta{
               stop_reason: :end_turn,
               usage: %LlmCall.Usage{
                 input_tokens: 12,
                 output_tokens: 1,
                 cache_read_tokens: 2,
                 total_tokens: 15
               }
             } = Enum.at(events, 1).delta
    end

    test "tool_use blocks emit tool_call_start, deltas and tool_call_stop and assemble" do
      {_state, events} = run_stream(Fx.tool_stream())

      assert Enum.map(events, & &1.type) == [
               :message_start,
               :tool_call_start,
               :tool_call_delta,
               :tool_call_delta,
               :tool_call_stop,
               :message_delta,
               :message_stop
             ]

      assembler = LlmCall.StreamAssembler.new(json_decoder: &LlmCall.TestJSON.decode/1)

      {_assembler, calls} =
        Enum.reduce(events, {assembler, []}, fn event, {assembler, acc} ->
          {:ok, assembler, new} = LlmCall.StreamAssembler.feed(assembler, event)
          {assembler, acc ++ new}
        end)

      assert [
               %ToolCall{
                 id: "toolu_1",
                 name: "get_weather",
                 arguments: %{"city" => "Oslo"},
                 index: 0
               }
             ] = calls
    end

    test "thinking deltas and signature deltas both map to thinking_delta" do
      {_state, events} = run_stream(Fx.thinking_stream())
      thinking = Enum.filter(events, &(&1.type == :thinking_delta))

      assert Enum.map(thinking, & &1.delta.text) == ["think", ""]
      assert List.last(thinking).delta.signature == "sig"
    end

    test "ping emits no events and error payloads become typed errors" do
      state = stream_state()

      assert {:ok, [], ^state} =
               Messages.decode_stream_event(%{"type" => "ping"}, %Config{}, state)

      assert {:error, %Error{kind: :provider}} =
               Messages.decode_stream_event(
                 %{"type" => "error", "error" => Fx.error_payload()["error"]},
                 %Config{},
                 state
               )
    end

    test "unknown event types are preserved as Raw message deltas" do
      state = stream_state()

      event = %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "citations_delta", "citation" => %{}}
      }

      assert {:ok,
              [
                %LlmCall.StreamEvent{
                  type: :message_delta,
                  delta: %LlmCall.StreamDelta.Raw{data: data}
                }
              ], _state} = Messages.decode_stream_event(event, %Config{}, state)

      assert data["data"]["type"] == "citations_delta"
    end

    test "capture_raw :all keeps raw events, and an unstopped stream fails to flush" do
      event = Fx.text_stream() |> Enum.at(2)

      assert {:ok, [%LlmCall.StreamEvent{raw: ^event}], state} =
               Messages.decode_stream_event(
                 event,
                 %Config{capture_raw: :all},
                 stream_state(%Config{capture_raw: :all})
               )

      # The fixture never reached `message_stop`, so the body was cut short; this codec
      # used to end it silently.
      assert {:error, %Error{kind: :invalid_response, message: message}} =
               Messages.finish_stream(state, %Config{})

      assert message =~ "without message_stop"
    end
  end

  describe "review fixes" do
    test "role rules reject parts that cannot appear in that turn" do
      cases = [
        [%Message{role: :user, content: [%ToolCall{id: "c", name: "f", arguments: %{}}]}],
        [%Message{role: :assistant, content: [%ToolResult{call_id: "c", content: "x"}]}],
        [%Message{role: :user, content: []}],
        [%Message{role: :assistant, content: []}],
        [%Message{role: :user, content: [%Content.Thinking{text: "t", signature: "s"}]}]
      ]

      for messages <- cases do
        assert {:error, %Error{kind: :validation}} =
                 Messages.validate_request(text_request(messages: messages), %Config{})

        assert {:error, %Error{kind: :validation}} =
                 Messages.encode_request(text_request(messages: messages), %Config{})
      end
    end

    test "reasoning and tool provider options are merged into their native locations" do
      reasoning = %Reasoning{budget_tokens: 1024, provider_options: %{"display" => "omitted"}}

      assert encode(text_request(reasoning: reasoning, params: %{max_tokens: 2048})).body[
               "thinking"
             ] == %{
               "type" => "enabled",
               "budget_tokens" => 1024,
               "display" => "omitted"
             }

      tools = [
        %ToolSpec{name: "f", provider_options: %{"cache_control" => %{"type" => "ephemeral"}}}
      ]

      assert encode(text_request(tools: tools)).body["tools"]
             |> hd()
             |> Map.fetch!("cache_control") == %{"type" => "ephemeral"}
    end

    test "strict tools are rejected when the protocol cannot express them" do
      tools = [%ToolSpec{name: "f", strict: true}]

      assert {:error, %Error{kind: :validation}} =
               Messages.validate_request(text_request(tools: tools), %Config{})

      assert {:error, %Error{kind: :validation}} =
               Messages.encode_request(text_request(tools: tools), %Config{})
    end

    test "a tool call whose only arguments are undecodable is rejected" do
      messages = [
        %Message{role: :assistant, content: [%ToolCall{id: "t1", name: "f", raw_arguments: "{"}]}
      ]

      assert {:error, %Error{kind: :validation}} =
               Messages.validate_request(text_request(messages: messages), %Config{})
    end
  end

  describe "deferred minors" do
    test "an empty system part list sends no system field" do
      refute Map.has_key?(encode(text_request(system: [])).body, "system")
    end

    test "a raw system block is passed through, so a cache breakpoint can be placed" do
      # Anthropic's prompt cache is opt-in: `cache_control` has to sit on a block, and the
      # system prompt is where the stable prefix ends. The IR has no field for a breakpoint,
      # so `Content.Raw` is the escape hatch — the same one a message block already uses.
      system = [
        %Content.Text{text: "long instructions"},
        %Content.Raw{
          type: "text",
          data: %{
            "type" => "text",
            "text" => "tail",
            "cache_control" => %{"type" => "ephemeral"}
          }
        }
      ]

      assert %{"system" => [%{"text" => "long instructions"}, cached]} =
               encode(text_request(system: system)).body

      assert cached["cache_control"] == %{"type" => "ephemeral"}
      assert cached["text"] == "tail"
    end

    test "a raw system block without a map payload is still rejected" do
      system = [%Content.Raw{type: "text"}]

      assert {:error, %Error{kind: :validation, message: message}} =
               Messages.validate_request(text_request(system: system), %Config{})

      assert message =~ "requires a map payload"
    end
  end

  describe "modalities" do
    test "text is the only accepted output modality" do
      refute Map.has_key?(encode(text_request()).body, "responseModalities")

      for modalities <- [[:image], [:text, :image], [:video]] do
        request = text_request(modalities: modalities)

        assert {:error, %Error{kind: :validation, message: message}} =
                 Messages.validate_request(request, %Config{})

        assert message =~ "modality"
        assert {:error, %Error{kind: :validation}} = Messages.encode_request(request, %Config{})
      end
    end

    test "capabilities declare text output only" do
      assert Messages.capabilities(text_request(), %Config{}).modalities == [:text]
    end
  end
end

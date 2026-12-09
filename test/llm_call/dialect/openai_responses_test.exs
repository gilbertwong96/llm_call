defmodule LlmCall.Dialect.OpenAIResponsesTest do
  use ExUnit.Case, async: true

  alias LlmCall.Dialect.OpenAI.Responses

  alias LlmCall.{
    Config,
    Content,
    Error,
    Message,
    Reasoning,
    Request,
    StreamDelta,
    StreamEvent,
    ToolCall,
    ToolResult,
    ToolSpec
  }

  alias LlmCall.Fixtures.OpenAIResponses, as: Fx

  defp encode(request, config \\ %Config{}) do
    assert {:ok, encoded} = Responses.encode_request(request, config)
    encoded
  end

  defp text_request(overrides \\ []) do
    struct(
      %Request{
        model: "gpt-4.1",
        messages: [%Message{role: :user, content: [%Content.Text{text: "Hello"}]}]
      },
      overrides
    )
  end

  defp stream_events(events, config \\ %Config{}) do
    {:ok, state} = Responses.init_stream(text_request(), config)

    {events, _state} =
      Enum.reduce(events, {[], state}, fn event, {acc, state} ->
        assert {:ok, new_events, state} = Responses.decode_stream_event(event, config, state)
        {acc ++ new_events, state}
      end)

    events
  end

  defp thinking_deltas(events) do
    events
    |> Enum.filter(&(&1.type == :thinking_delta))
    |> Enum.map(& &1.delta)
  end

  defp fold(events) do
    events
    |> Enum.reduce([], &fold_event/2)
    |> Enum.map(fn {_key, block} -> block end)
  end

  defp fold_event(%StreamEvent{type: :thinking_delta, index: index, delta: delta}, blocks) do
    upsert(blocks, {:thinking, index}, fn
      nil ->
        %Content.Thinking{text: delta.text, signature: delta.signature, id: delta.id}

      block ->
        %{
          block
          | text: block.text <> delta.text,
            signature: delta.signature || block.signature,
            id: delta.id || block.id
        }
    end)
  end

  defp fold_event(
         %StreamEvent{type: :text_delta, index: index, delta: %StreamDelta.Text{text: text}},
         blocks
       ) do
    upsert(blocks, {:text, index}, fn
      nil -> %Content.Text{text: text}
      block -> %{block | text: block.text <> text}
    end)
  end

  defp fold_event(
         %StreamEvent{type: :message_delta, delta: %StreamDelta.Raw{data: data}},
         blocks
       ) do
    blocks ++ [{{:raw, length(blocks)}, %Content.Raw{type: "reasoning", data: data}}]
  end

  defp fold_event(_event, blocks), do: blocks

  defp upsert(blocks, key, fun) do
    case Enum.find_index(blocks, fn {existing, _block} -> existing == key end) do
      nil -> blocks ++ [{key, fun.(nil)}]
      at -> List.update_at(blocks, at, fn {existing, block} -> {existing, fun.(block)} end)
    end
  end

  test "a response.created whose response is not an object is rejected, not raised" do
    # An all-nil delta has to mean "the provider announced no identity". Degrading a malformed
    # payload to `%{}` would produce the same delta for a different fact, so the envelope is
    # refused by name — the guard Anthropic already has for `message_start.message`.
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    for bad <- ["oops", [], 42] do
      assert {:error, %Error{kind: :invalid_response, message: message}} =
               Responses.decode_stream_event(
                 %{"type" => "response.created", "response" => bad},
                 %Config{},
                 state
               )

      assert message =~ "response.created response must be an object"
    end
  end

  test "response.created carries the response id and model" do
    events = stream_events(Fx.text_stream())

    assert Enum.at(events, 0).delta == %LlmCall.StreamDelta.MessageStart{
             id: "resp_1",
             model: "gpt-4.1"
           }
  end

  test "a reasoning or argument delta whose payload is not a string is rejected" do
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    for type <- [
          "response.reasoning_summary_text.delta",
          "response.reasoning_text.delta",
          "response.function_call_arguments.delta"
        ] do
      assert {:error, %LlmCall.Error{kind: :invalid_response, message: message}} =
               Responses.decode_stream_event(%{"type" => type, "delta" => nil}, %Config{}, state)

      assert message =~ "is not a string"
    end
  end

  test "a text delta whose payload is not a string is an invalid response" do
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:error, %LlmCall.Error{kind: :invalid_response, message: message}} =
             Responses.decode_stream_event(
               %{"type" => "response.output_text.delta", "delta" => nil},
               %Config{},
               state
             )

    assert message =~ "text delta is not a string"
  end

  test "info/0 declares the protocol and IR version" do
    assert %LlmCall.Codec.Info{name: :openai_responses, protocol: :openai_responses} =
             Responses.info()
  end

  test "encodes a minimal text request as input items" do
    encoded = encode(text_request())

    assert encoded.method == :post
    assert encoded.path == "/v1/responses"

    assert encoded.body == %{
             "model" => "gpt-4.1",
             "input" => [
               %{
                 "type" => "message",
                 "role" => "user",
                 "content" => [%{"type" => "input_text", "text" => "Hello"}]
               }
             ]
           }
  end

  test "system string and system parts become instructions" do
    assert encode(text_request(system: "be nice")).body["instructions"] == "be nice"

    assert encode(text_request(system: [%Content.Text{text: "a"}, %Content.Text{text: "b"}])).body[
             "instructions"
           ] == "a\nb"
  end

  test "assistant tool calls and user tool results become typed items" do
    call = %ToolCall{id: "call_1", name: "f", arguments: %{"x" => 1}}

    assistant = %Message{
      role: :assistant,
      content: [%Content.Text{text: "let me check"}, call]
    }

    result = %ToolResult{call_id: "call_1", content: "42"}
    user = %Message{role: :user, content: [result, %Content.Text{text: "thanks"}]}

    input = encode(text_request(messages: [assistant, user])).body["input"]

    assert input == [
             %{
               "type" => "message",
               "role" => "assistant",
               "content" => [%{"type" => "input_text", "text" => "let me check"}]
             },
             %{
               "type" => "function_call",
               "call_id" => "call_1",
               "name" => "f",
               "arguments" => ~s({"x":1})
             },
             %{
               "type" => "function_call_output",
               "call_id" => "call_1",
               "output" => "42"
             },
             %{
               "type" => "message",
               "role" => "user",
               "content" => [%{"type" => "input_text", "text" => "thanks"}]
             }
           ]
  end

  test "raw tool arguments win over the decoded map" do
    call = %ToolCall{id: "call_1", name: "f", raw_arguments: ~s({"x":2}), arguments: %{"x" => 1}}

    [item] =
      encode(text_request(messages: [%Message{role: :assistant, content: [call]}])).body["input"]

    assert item["arguments"] == ~s({"x":2})
  end

  test "images and files encode as input parts" do
    image = %Content.Image{source: {:base64, "AAA"}, media_type: "image/png"}
    file = %Content.File{source: {:file_id, "file_1"}, filename: "a.pdf"}
    message = %Message{role: :user, content: [image, file]}

    [%{"content" => content}] = encode(text_request(messages: [message])).body["input"]

    assert content == [
             %{
               "type" => "input_image",
               "image_url" => "data:image/png;base64,AAA"
             },
             %{
               "type" => "input_file",
               "file_id" => "file_1",
               "filename" => "a.pdf"
             }
           ]
  end

  test "tools, tool_choice and strict map to the flat Responses envelope" do
    tools = [
      %ToolSpec{
        name: "f",
        description: "d",
        parameters: %{"type" => "object"},
        strict: true
      }
    ]

    body = encode(text_request(tools: tools, tool_choice: {:tool, "f"})).body

    assert body["tools"] == [
             %{
               "type" => "function",
               "name" => "f",
               "description" => "d",
               "parameters" => %{"type" => "object"},
               "strict" => true
             }
           ]

    assert body["tool_choice"] == %{"type" => "function", "name" => "f"}
  end

  test "builtin tools pass through with their native configuration" do
    tool = %ToolSpec{
      kind: :builtin,
      name: "web_search",
      provider_options: %{"search_context_size" => "low"}
    }

    assert encode(text_request(tools: [tool])).body["tools"] == [
             %{"type" => "web_search", "search_context_size" => "low"}
           ]
  end

  test "output formats map to text.format" do
    assert encode(text_request(output: :json_object)).body["text"] == %{
             "format" => %{"type" => "json_object"}
           }

    schema = {:json_schema, "s", %{"type" => "object"}, true}

    assert encode(text_request(output: schema)).body["text"] == %{
             "format" => %{
               "type" => "json_schema",
               "name" => "s",
               "schema" => %{"type" => "object"},
               "strict" => true
             }
           }
  end

  test "reasoning effort and summary map to the reasoning object" do
    reasoning = %Reasoning{effort: :high, summary: :auto}

    assert encode(text_request(reasoning: reasoning)).body["reasoning"] == %{
             "effort" => "high",
             "summary" => "auto"
           }
  end

  test "params map max_tokens to max_output_tokens" do
    body = encode(text_request(params: %{max_tokens: 64, temperature: 0.2})).body

    assert body["max_output_tokens"] == 64
    assert body["temperature"] == 0.2
  end

  test "provider_options merge store and previous_response_id beside the canonical body" do
    options = %{openai: %{"store" => true, "previous_response_id" => "resp_0"}}
    body = encode(text_request(provider_options: options)).body

    assert body["store"] == true
    assert body["previous_response_id"] == "resp_0"
  end

  test "known native provider options are type-checked" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(provider_options: %{openai: %{"access_programs" => "blue"}}),
               %Config{}
             )

    assert message =~ "access_programs"

    assert :ok ==
             Responses.validate_request(
               text_request(
                 provider_options: %{
                   openai: %{"access_programs" => %{"cyber" => "daybreak_blue"}}
                 }
               ),
               %Config{}
             )
  end

  test "config default provider options apply and the request wins" do
    config = %Config{
      default_provider_options: %{openai: %{"store" => false, "metadata" => %{"a" => 1}}}
    }

    request = text_request(provider_options: %{openai: %{"store" => true}})
    body = encode(request, config).body

    assert body["store"] == true
    assert body["metadata"] == %{"a" => 1}
  end

  test "reserved provider options are validation errors" do
    for options <- [%{"model" => "evil"}, %{"input" => []}, %{"reasoning" => %{}}] do
      assert {:error, %Error{kind: :validation, message: message}} =
               Responses.validate_request(
                 text_request(provider_options: %{openai: options}),
                 %Config{}
               )

      assert message =~ "canonical field"
    end
  end

  test "an assistant thinking block replays as the reasoning item it came from" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [
          %Content.Thinking{text: "why", signature: "enc_1", id: "rs_1"},
          %Content.Text{text: "answer"}
        ]
      }
    ]

    assert [
             %{"role" => "user"},
             %{
               "type" => "reasoning",
               "id" => "rs_1",
               "summary" => [%{"type" => "summary_text", "text" => "why"}],
               "encrypted_content" => "enc_1"
             },
             %{"type" => "message", "role" => "assistant"}
           ] = encode(text_request(messages: messages)).body["input"]
  end

  test "a reasoning item comes before the function call it preceded" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [
          %Content.Thinking{text: "why", id: "rs_1"},
          %ToolCall{id: "call_1", name: "get_weather", arguments: %{"city" => "Oslo"}}
        ]
      }
    ]

    input = encode(text_request(messages: messages)).body["input"]

    assert [%{"role" => "user"}, %{"type" => "reasoning"}, %{"type" => "function_call"}] = input

    refute Map.has_key?(Enum.at(input, 1), "encrypted_content")
  end

  test "two thinking blocks keep the order they were decoded in, each ahead of its tool call" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [
          %Content.Thinking{text: "first", id: "rs_1"},
          %ToolCall{id: "call_1", name: "get_weather", arguments: %{"city" => "Oslo"}},
          %Content.Thinking{text: "second", id: "rs_2"},
          %ToolCall{id: "call_2", name: "get_time", arguments: %{}}
        ]
      }
    ]

    assert [
             %{"role" => "user"},
             %{"type" => "reasoning", "id" => "rs_1"},
             %{"type" => "function_call", "call_id" => "call_1"},
             %{"type" => "reasoning", "id" => "rs_2"},
             %{"type" => "function_call", "call_id" => "call_2"}
           ] = encode(text_request(messages: messages)).body["input"]
  end

  test "a thinking block, the text and the tool call keep the order they were decoded in" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [
          %Content.Thinking{text: "why", id: "rs_1"},
          %Content.Text{text: "answer"},
          %ToolCall{id: "call_1", name: "get_weather", arguments: %{"city" => "Oslo"}}
        ]
      }
    ]

    assert [
             %{"role" => "user"},
             %{"type" => "reasoning", "id" => "rs_1"},
             %{"type" => "message", "role" => "assistant"},
             %{"type" => "function_call", "call_id" => "call_1"}
           ] = encode(text_request(messages: messages)).body["input"]
  end

  test "a reasoning item with nothing after it is refused even when the turn has a tool call" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [
          %ToolCall{id: "call_1", name: "get_weather", arguments: %{"city" => "Oslo"}},
          %Content.Thinking{text: "why", id: "rs_1"}
        ]
      }
    ]

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(text_request(messages: messages), %Config{})

    assert message =~ "messages[1] carries a reasoning item"
  end

  test "a reasoning item without an id is a validation error" do
    messages = [
      %Message{role: :assistant, content: [%Content.Thinking{text: "why", signature: "enc_1"}]}
    ]

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(text_request(messages: messages), %Config{})

    assert message =~ "reasoning items require an id to be replayed"
  end

  test "a thinking-only assistant turn is refused: the item needs what it preceded" do
    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{
        role: :assistant,
        content: [%Content.Thinking{text: "why", signature: "enc_1", id: "rs_1"}]
      }
    ]

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(text_request(messages: messages), %Config{})

    assert message =~ "messages[1] carries a reasoning item with no message or tool call after it"

    assert {:error, %Error{kind: :validation}} =
             Responses.encode_request(text_request(messages: messages), %Config{})
  end

  test "a reasoning item with no summary text decodes as Raw and goes back verbatim" do
    item = %{
      "type" => "reasoning",
      "id" => "rs_9",
      "summary" => [],
      "encrypted_content" => "enc_9"
    }

    payload = %{
      "id" => "resp_9",
      "model" => "o4-mini",
      "status" => "completed",
      "output" => [
        item,
        %{
          "type" => "message",
          "id" => "msg_9",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "hi", "annotations" => []}]
        }
      ]
    }

    assert {:ok, %{content: [%Content.Raw{type: "reasoning", data: ^item}, %Content.Text{}]}} =
             Responses.decode_response(payload, %Config{})

    assert {:ok, encoded} =
             Responses.encode_request(
               text_request(
                 messages: [
                   %Message{
                     role: :assistant,
                     content: [
                       %Content.Raw{type: "reasoning", data: item},
                       %Content.Text{text: "hi"}
                     ]
                   }
                 ]
               ),
               %Config{}
             )

    assert [^item, %{"type" => "message"}] = encoded.body["input"]
  end

  test "a raw reasoning item at the end of a turn is refused" do
    item = %{"type" => "reasoning", "id" => "rs_9", "summary" => []}

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(
                 messages: [
                   %Message{
                     role: :assistant,
                     content: [
                       %Content.Text{text: "hi"},
                       %Content.Raw{type: "reasoning", data: item}
                     ]
                   }
                 ]
               ),
               %Config{}
             )

    assert message =~
             "messages[0] carries a reasoning item with no message or tool call after it"
  end

  test "a raw additional_tools item is encoded verbatim, in order" do
    item = %{"type" => "additional_tools", "tools" => [%{"type" => "function", "name" => "f"}]}

    messages = [
      %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
      %Message{role: :assistant, content: [%Content.Raw{type: "additional_tools", data: item}]},
      %Message{role: :user, content: [%Content.Raw{type: "additional_tools", data: item}]}
    ]

    assert [
             %{"type" => "message", "role" => "user"},
             ^item,
             ^item
           ] = encode(text_request(messages: messages)).body["input"]
  end

  test "two raw items stay two elements and keep their position between text runs" do
    first = %{"type" => "additional_tools", "tools" => []}
    second = %{"type" => "tool_search_call", "id" => "ts_1"}

    messages = [
      %Message{
        role: :user,
        content: [
          %Content.Text{text: "before"},
          %Content.Raw{type: "additional_tools", data: first},
          %Content.Raw{type: "tool_search_call", data: second},
          %Content.Text{text: "after"}
        ]
      }
    ]

    assert [
             %{"type" => "message", "role" => "user", "content" => [%{"text" => "before"}]},
             ^first,
             ^second,
             %{"type" => "message", "role" => "user", "content" => [%{"text" => "after"}]}
           ] = encode(text_request(messages: messages)).body["input"]
  end

  test "a raw item without a binary type, without a map payload, or that cannot be encoded is refused" do
    for {part, message} <- [
          {%Content.Raw{type: "x", data: %{}}, "raw content requires an item type"},
          {%Content.Raw{type: "x", data: %{type: "additional_tools"}},
           "raw content requires an item type"},
          {%Content.Raw{type: "x", data: "not a map"}, "raw content requires a map payload"},
          {%Content.Raw{type: "x", data: %{"type" => "x", "bad" => {1, 2}}},
           "raw content must be JSON-encodable"}
        ] do
      assert {:error, %Error{kind: :validation, message: text}} =
               Responses.validate_request(
                 text_request(messages: [%Message{role: :user, content: [part]}]),
                 %Config{}
               )

      assert text =~ message
    end
  end

  test "an output item the decoder does not model round-trips through encode" do
    item = %{
      "type" => "web_search_call",
      "id" => "ws_1",
      "status" => "completed",
      "action" => %{"type" => "search", "query" => "elixir"}
    }

    payload = %{
      "id" => "resp_4",
      "model" => "o4-mini",
      "status" => "completed",
      "output" => [
        item,
        %{
          "type" => "message",
          "id" => "m",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "hi", "annotations" => []}]
        }
      ]
    }

    assert {:ok, %{content: [%Content.Raw{type: "web_search_call", data: ^item} | _]}} =
             Responses.decode_response(payload, %Config{})

    assert {:ok, encoded} =
             Responses.encode_request(
               text_request(
                 messages: [
                   %Message{
                     role: :assistant,
                     content: [
                       %Content.Raw{type: "web_search_call", data: item},
                       %Content.Text{text: "hi"}
                     ]
                   }
                 ]
               ),
               %Config{}
             )

    assert [^item, _] = encoded.body["input"]
  end

  test "a decoded annotation is not an input item and is refused on the way back" do
    assert {:ok, %{content: content}} =
             Responses.decode_response(Fx.annotated_response(), %Config{})

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(messages: [%Message{role: :assistant, content: content}]),
               %Config{}
             )

    assert message =~ "a message content part is not an input item"
  end

  test "a decoded refusal is not an input item and is refused on the way back" do
    payload = %{
      "id" => "resp_5",
      "model" => "o4-mini",
      "status" => "completed",
      "output" => [
        %{
          "type" => "message",
          "id" => "m",
          "role" => "assistant",
          "content" => [%{"type" => "refusal", "refusal" => "I cannot"}]
        }
      ]
    }

    assert {:ok, %{content: content}} = Responses.decode_response(payload, %Config{})
    assert [%Content.Raw{type: "refusal"}] = content

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(messages: [%Message{role: :assistant, content: content}]),
               %Config{}
             )

    assert message =~ "a message content part is not an input item"
  end

  test "an unmodelled message content part decodes as a content part and is refused" do
    payload = %{
      "id" => "resp_6",
      "model" => "o4-mini",
      "status" => "completed",
      "output" => [
        %{
          "type" => "message",
          "id" => "m",
          "role" => "assistant",
          "content" => [%{"type" => "audio", "data" => "AAA"}]
        }
      ]
    }

    assert {:ok, %{content: [%Content.Raw{type: "content_part", data: %{"type" => "audio"}}]}} =
             Responses.decode_response(payload, %Config{})

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(
                 messages: [
                   %Message{
                     role: :assistant,
                     content: [%Content.Raw{type: "content_part", data: %{"type" => "audio"}}]
                   }
                 ]
               ),
               %Config{}
             )

    assert message =~ "a message content part is not an input item"
  end

  test "a raw reasoning item at the end of a user turn is refused too" do
    item = %{"type" => "reasoning", "id" => "rs_9", "summary" => []}

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(
                 messages: [
                   %Message{
                     role: :user,
                     content: [
                       %Content.Text{text: "hi"},
                       %Content.Raw{type: "reasoning", data: item}
                     ]
                   }
                 ]
               ),
               %Config{}
             )

    assert message =~ "messages[0] carries a reasoning item"
  end

  test "a user turn emits its tool results before its message, whatever the part order" do
    input =
      encode(
        text_request(
          messages: [
            %Message{
              role: :assistant,
              content: [%ToolCall{id: "call_1", name: "f", arguments: %{}}]
            },
            %Message{
              role: :user,
              content: [
                %Content.Text{text: "thanks"},
                %ToolResult{call_id: "call_1", content: "42"}
              ]
            }
          ]
        )
      ).body["input"]

    assert [
             %{"type" => "function_call"},
             %{"type" => "function_call_output"},
             %{"type" => "message", "role" => "user"}
           ] = input
  end

  test "a raw item keeps its position between two assistant text runs" do
    item = %{"type" => "additional_tools", "tools" => []}

    input =
      encode(
        text_request(
          messages: [
            %Message{
              role: :assistant,
              content: [
                %Content.Text{text: "before"},
                %Content.Raw{type: "additional_tools", data: item},
                %Content.Text{text: "after"}
              ]
            }
          ]
        )
      ).body["input"]

    assert [
             %{"type" => "message", "role" => "assistant", "content" => [%{"text" => "before"}]},
             ^item,
             %{"type" => "message", "role" => "assistant", "content" => [%{"text" => "after"}]}
           ] = input
  end

  test "unsupported canonical values are validation errors, never silent drops" do
    assert {:error, %Error{message: raw_message}} =
             Responses.validate_request(
               text_request(
                 messages: [
                   %Message{role: :user, content: [%Content.Raw{type: "blob", data: %{}}]}
                 ]
               ),
               %Config{}
             )

    assert raw_message =~ "raw content"

    assert {:error, %Error{message: params_message}} =
             Responses.validate_request(text_request(params: %{stop: ["x"]}), %Config{})

    assert params_message =~ "stop"

    assert {:error, %Error{message: budget_message}} =
             Responses.validate_request(
               text_request(reasoning: %Reasoning{budget_tokens: 1024}),
               %Config{}
             )

    assert budget_message =~ "budget_tokens"
  end

  test "base64 images require a media type and tool_choice needs tools" do
    image = %Content.Image{source: {:base64, "AAA"}}

    assert {:error, %Error{message: message}} =
             Responses.validate_request(
               text_request(messages: [%Message{role: :user, content: [image]}]),
               %Config{}
             )

    assert message =~ "media_type"

    assert {:error, %Error{message: choice_message}} =
             Responses.validate_request(text_request(tool_choice: :required), %Config{})

    assert choice_message =~ "requires at least one tool"

    assert {:error, %Error{message: allowed_message}} =
             Responses.validate_request(
               text_request(tools: [%ToolSpec{name: "f"}], tool_choice: {:allowed, ["f"]}),
               %Config{}
             )

    assert allowed_message =~ "is not supported"
  end

  test "decodes a text response with output items and usage" do
    assert {:ok, %LlmCall.Response{} = response} =
             Responses.decode_response(Fx.text_response(), %Config{})

    assert response.id == "resp_1"
    assert response.model == "gpt-4.1"
    assert response.stop_reason == :end_turn
    assert [%Content.Text{text: "Hello there"}] = response.content

    assert %LlmCall.Usage{
             input_tokens: 12,
             output_tokens: 5,
             total_tokens: 17,
             cache_read_tokens: 3,
             reasoning_tokens: 0
           } = response.usage
  end

  test "decodes annotations and unknown items without dropping them" do
    assert {:ok, %{content: content}} =
             Responses.decode_response(Fx.annotated_response(), %Config{})

    assert [
             %Content.Text{text: "See the file"},
             %Content.Raw{type: "annotation", data: %{"file_id" => "file_1"}}
           ] = content

    assert {:ok, %{content: [%Content.Raw{type: "web_search_call"}]}} =
             Responses.decode_response(Fx.builtin_tool_response(), %Config{})
  end

  test "decodes a function call with its call_id and arguments" do
    assert {:ok, %{content: [%ToolCall{} = call], stop_reason: :tool_calls}} =
             Responses.decode_response(Fx.tool_call_response(), %Config{})

    assert call.id == "call_1"
    assert call.name == "get_weather"
    assert call.arguments == %{"city" => "Oslo"}
    assert call.raw_arguments == ~s({"city":"Oslo"})
  end

  test "non-list annotations are ignored instead of raising" do
    payload =
      put_in(
        Fx.text_response(),
        ["output", Access.at(0), "content", Access.at(0), "annotations"],
        %{"unexpected" => true}
      )

    assert {:ok, %{content: [%Content.Text{text: "Hello there"}]}} =
             Responses.decode_response(payload, %Config{})
  end

  test "a malformed item or part is tolerated instead of raising" do
    assert {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:ok, [], state} =
             Responses.decode_stream_event(
               %{"type" => "response.output_item.added", "output_index" => 0, "item" => "bad"},
               %Config{},
               state
             )

    assert {:ok, [%StreamEvent{type: :content_start}], _state} =
             Responses.decode_stream_event(
               %{
                 "type" => "response.content_part.added",
                 "output_index" => 0,
                 "part" => "bad"
               },
               %Config{},
               state
             )
  end

  test "a non-object stream event is an invalid_response error" do
    assert {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:error, %Error{kind: :invalid_response}} =
             Responses.decode_stream_event("not an event", %Config{}, state)
  end

  test "decodes reasoning summaries into thinking with the encrypted signature" do
    assert {:ok, %{content: [%Content.Thinking{} = thinking, %Content.Text{}]}} =
             Responses.decode_response(Fx.reasoning_response(), %Config{})

    assert thinking.text == "Checked the weather"
    assert thinking.id == "rs_1"
    assert thinking.signature == "enc_1"
  end

  test "incomplete responses carry a stop reason, failed responses are typed errors" do
    assert {:ok, %{stop_reason: :max_tokens}} =
             Responses.decode_response(Fx.incomplete_response(), %Config{})

    assert {:error, %Error{kind: :provider, code: "server_error", retryable?: true}} =
             Responses.decode_response(Fx.failed_response(), %Config{})
  end

  test "decode_error/2 normalizes the error envelope" do
    assert %Error{kind: :provider, message: "bad request", code: "invalid"} =
             Responses.decode_error(Fx.error_payload(), %Config{})
  end

  test "capture_raw keeps the response payload only when asked" do
    assert {:ok, %{raw: nil}} = Responses.decode_response(Fx.text_response(), %Config{})

    assert {:ok, %{raw: %{"id" => "resp_1"}}} =
             Responses.decode_response(Fx.text_response(), %Config{capture_raw: :response})
  end

  test "streams text as lifecycle and delta events" do
    message = Fx.message_item("msg_1", [])

    events =
      stream_events([
        Fx.created(),
        Fx.in_progress(),
        Fx.output_item_added(message, 0),
        Fx.content_part_added(%{"type" => "output_text", "text" => ""}, 0),
        Fx.text_delta("Hel"),
        Fx.text_delta("lo"),
        Fx.text_done("Hello"),
        Fx.content_part_done(%{"type" => "output_text", "text" => "Hello"}, 0),
        Fx.output_item_done(message, 0),
        Fx.completed()
      ])

    assert Enum.map(events, & &1.type) == [
             :message_start,
             :content_start,
             :text_delta,
             :text_delta,
             :content_stop,
             :message_delta,
             :message_stop
           ]

    assert [
             %StreamEvent{delta: %StreamDelta.Text{text: "Hel"}},
             %StreamEvent{delta: %StreamDelta.Text{text: "lo"}}
           ] = Enum.filter(events, &(&1.type == :text_delta))

    assert %StreamEvent{delta: %StreamDelta.MessageDelta{stop_reason: :end_turn, usage: usage}} =
             Enum.find(events, &(&1.type == :message_delta))

    assert %LlmCall.Usage{total_tokens: 17} = usage
  end

  test "streams function calls with start, delta and stop" do
    item = %{"type" => "function_call", "call_id" => "call_1", "name" => "get_weather"}

    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(item, 0),
        Fx.arguments_delta(~s({"city":)),
        Fx.arguments_delta(~s("Oslo"})),
        Fx.arguments_done(~s({"city":"Oslo"})),
        Fx.output_item_done(item, 0),
        Fx.completed(Fx.tool_call_response())
      ])

    assert Enum.map(events, & &1.type) == [
             :message_start,
             :tool_call_start,
             :tool_call_delta,
             :tool_call_delta,
             :tool_call_stop,
             :message_delta,
             :message_stop
           ]

    assert %StreamEvent{delta: %StreamDelta.MessageDelta{stop_reason: :tool_calls}} =
             Enum.find(events, &(&1.type == :message_delta))
  end

  test "streams reasoning summaries as thinking deltas" do
    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(%{"type" => "reasoning"}, 0),
        Fx.reasoning_delta("Checked"),
        Fx.reasoning_delta(" the weather"),
        Fx.completed(Fx.reasoning_response())
      ])

    assert [
             %StreamEvent{type: :thinking_delta, delta: %StreamDelta.Thinking{text: "Checked"}},
             %StreamEvent{
               type: :thinking_delta,
               delta: %StreamDelta.Thinking{text: " the weather"}
             }
           ] = Enum.filter(events, &(&1.type == :thinking_delta))
  end

  test "a streamed reasoning delta carries the item id, so the folded block replays" do
    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(Fx.reasoning_item(), 0),
        Fx.reasoning_delta("Checked"),
        Fx.reasoning_delta(" the weather"),
        Fx.output_item_added(%{"type" => "message", "role" => "assistant"}, 1),
        Fx.content_part_added(%{"type" => "output_text"}, 1),
        Fx.text_delta("It is sunny", 1),
        Fx.completed()
      ])

    assert [
             %Content.Thinking{text: "Checked the weather", id: "rs_1"},
             %Content.Text{text: "It is sunny"}
           ] = fold(events)

    input =
      encode(
        text_request(
          messages: [
            %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
            %Message{role: :assistant, content: fold(events)}
          ]
        )
      ).body["input"]

    assert [_, %{"type" => "reasoning", "id" => "rs_1"}, _] = input
  end

  test "a raw reasoning text delta carries the item id too" do
    events = stream_events([Fx.created(), Fx.reasoning_text_delta("why"), Fx.completed()])

    assert [%StreamDelta.Thinking{text: "why", id: "rs_1"}] = thinking_deltas(events)
  end

  test "junk on item_id is nil, not a raise" do
    for junk <- [42, %{}, "", []] do
      events =
        stream_events([Fx.created(), Fx.reasoning_delta("why", 0, item_id: junk), Fx.completed()])

      assert [%StreamDelta.Thinking{id: nil}] = thinking_deltas(events)
    end
  end

  test "a reasoning delta without an item id leaves the block refused on the way back" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("why", 0, item_id: nil),
        Fx.output_item_added(%{"type" => "message", "role" => "assistant"}, 1),
        Fx.content_part_added(%{"type" => "output_text"}, 1),
        Fx.text_delta("answer", 1),
        Fx.completed()
      ])

    assert [%Content.Thinking{id: nil}, %Content.Text{}] = fold(events)

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(
               text_request(messages: [%Message{role: :assistant, content: fold(events)}]),
               %Config{}
             )

    assert message =~ "reasoning items require an id to be replayed"
  end

  test "the terminal reasoning delta carries the item id and the encrypted content" do
    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(Fx.reasoning_item(), 0),
        Fx.reasoning_delta("Checked"),
        Fx.reasoning_delta(" the weather"),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.completed()
      ])

    assert [
             %StreamDelta.Thinking{text: "Checked"},
             %StreamDelta.Thinking{text: " the weather"},
             %StreamDelta.Thinking{text: "", id: "rs_1", signature: "enc_1"}
           ] = thinking_deltas(events)

    assert [%Content.Thinking{text: "Checked the weather", id: "rs_1", signature: "enc_1"}] =
             fold(events)
  end

  test "a summary that only arrives at output_item.done becomes the block's text" do
    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(Fx.reasoning_item(), 0),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{text: "Checked the weather", id: "rs_1", signature: "enc_1"}] =
             thinking_deltas(events)

    assert [%Content.Thinking{text: "Checked the weather", id: "rs_1", signature: "enc_1"}] =
             fold(events)
  end

  test "a folded streamed block encodes back with its encrypted content" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("Checked the weather"),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.output_item_added(%{"type" => "message", "role" => "assistant"}, 1),
        Fx.content_part_added(%{"type" => "output_text"}, 1),
        Fx.text_delta("It is sunny", 1),
        Fx.completed()
      ])

    input =
      encode(
        text_request(
          messages: [
            %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
            %Message{role: :assistant, content: fold(events)}
          ]
        )
      ).body["input"]

    assert [
             _,
             %{
               "type" => "reasoning",
               "id" => "rs_1",
               "summary" => [%{"type" => "summary_text", "text" => "Checked the weather"}],
               "encrypted_content" => "enc_1"
             },
             _
           ] = input
  end

  test "an item id that only arrives at output_item.done still reaches the folded block" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("why", 0, item_id: nil),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "why", id: "rs_1", signature: "enc_1"}] = fold(events)
  end

  test "encrypted content announced on output_item.added is never used" do
    added = Fx.reasoning_item(encrypted_content: "partial")
    done = Fx.reasoning_item() |> Map.delete("encrypted_content")

    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(added, 0),
        Fx.reasoning_delta("why"),
        Fx.output_item_done(done, 0),
        Fx.completed()
      ])

    assert [%Content.Thinking{signature: nil, id: "rs_1"}] = fold(events)
  end

  test "junk on encrypted_content is nil, not a raise" do
    for junk <- [42, %{}, "", []] do
      events =
        stream_events([
          Fx.created(),
          Fx.reasoning_delta("why"),
          Fx.output_item_done(Fx.reasoning_item(encrypted_content: junk), 0),
          Fx.completed()
        ])

      assert [%Content.Thinking{signature: nil}] = fold(events)
    end
  end

  test "two reasoning items keep their own ids and encrypted content" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("first", 0, item_id: "rs_1"),
        Fx.output_item_done(Fx.reasoning_item(id: "rs_1", encrypted_content: "enc_1"), 0),
        Fx.reasoning_delta("second", 1, item_id: "rs_2"),
        Fx.output_item_done(Fx.reasoning_item(id: "rs_2", encrypted_content: "enc_2"), 1),
        Fx.completed()
      ])

    assert [
             %Content.Thinking{text: "first", id: "rs_1", signature: "enc_1"},
             %Content.Thinking{text: "second", id: "rs_2", signature: "enc_2"}
           ] = fold(events)
  end

  test "a second output_item.done for the same reasoning item emits nothing" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("why"),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{}, %StreamDelta.Thinking{}] = thinking_deltas(events)
    assert [%Content.Thinking{text: "why"}] = fold(events)
  end

  test "a stream cut short before output_item.done has no terminal delta and still finalizes" do
    events = stream_events([Fx.created(), Fx.reasoning_delta("why"), Fx.incomplete_event()])

    assert [
             %StreamEvent{type: :message_start},
             %StreamEvent{type: :thinking_delta, delta: %StreamDelta.Thinking{signature: nil}},
             %StreamEvent{type: :message_delta, delta: %StreamDelta.MessageDelta{}},
             %StreamEvent{type: :message_stop}
           ] = events
  end

  test "an empty-summary reasoning item that streamed nothing arrives verbatim" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.output_item_added(item, 0),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert [%StreamEvent{type: :message_delta, index: 0, delta: %StreamDelta.Raw{data: ^item}}] =
             Enum.filter(events, &match?(%StreamDelta.Raw{}, &1.delta))
  end

  test "the terminal raw event keeps the output index of its item" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.output_item_done(item, 2),
        Fx.completed()
      ])

    assert [%StreamEvent{type: :message_delta, index: 2, delta: %StreamDelta.Raw{}}] =
             Enum.filter(events, &match?(%StreamDelta.Raw{}, &1.delta))
  end

  test "a verbatim reasoning item folds into raw content and encodes back as it arrived" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.output_item_done(item, 0),
        Fx.output_item_added(%{"type" => "message", "role" => "assistant"}, 1),
        Fx.content_part_added(%{"type" => "output_text"}, 1),
        Fx.text_delta("It is sunny", 1),
        Fx.completed()
      ])

    assert [%Content.Raw{type: "reasoning", data: ^item}, %Content.Text{}] = fold(events)

    input =
      encode(
        text_request(
          messages: [
            %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
            %Message{role: :assistant, content: fold(events)}
          ]
        )
      ).body["input"]

    assert [_, ^item, _] = input
  end

  test "an empty-summary item keeps the text that was streamed for it" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("why"),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "why", id: "rs_1", signature: "enc_1"}] = fold(events)
    refute Enum.any?(events, &match?(%StreamDelta.Raw{}, &1.delta))
  end

  test "two summary parts fold to the text the decoder produces" do
    item =
      Fx.reasoning_item(
        summary: [
          %{"type" => "summary_text", "text" => "a"},
          %{"type" => "summary_text", "text" => "b"}
        ]
      )

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("b", 0, summary_index: 1),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert {:ok, %{content: [%Content.Thinking{text: decoded}]}} =
             Responses.decode_response(%{"output" => [item], "status" => "completed"}, %Config{})

    assert [%Content.Thinking{text: "a\nb"}] = fold(events)
    assert decoded == "a\nb"
  end

  test "a part index the provider omits never invents a newline" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: nil),
        Fx.reasoning_delta("b", 0, summary_index: nil),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "ab"}] = fold(events)
  end

  test "summary and raw reasoning text deltas get no newline between kinds" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_text_delta("b", 0, content_index: 0),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "ab"}] = fold(events)
  end

  test "an empty delta does not hide the item's own text" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta(""),
        Fx.output_item_done(Fx.reasoning_item(), 0),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{text: "Checked the weather", id: "rs_1", signature: "enc_1"}] =
             thinking_deltas(events)

    assert [%Content.Thinking{text: "Checked the weather", id: "rs_1", signature: "enc_1"}] =
             fold(events)
  end

  test "an empty delta at a part boundary does not swallow the item's text" do
    item =
      Fx.reasoning_item(
        summary: [
          %{"type" => "summary_text", "text" => ""},
          %{"type" => "summary_text", "text" => "Checked the weather"}
        ]
      )

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("", 0, summary_index: 0),
        Fx.reasoning_delta("", 0, summary_index: 1),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{text: "\nChecked the weather", id: "rs_1", signature: "enc_1"}] =
             thinking_deltas(events)

    assert [%Content.Thinking{text: "\nChecked the weather"}] = fold(events)
  end

  test "an empty final part still marks the boundary the decoder marks" do
    item =
      Fx.reasoning_item(
        summary: [
          %{"type" => "summary_text", "text" => "a"},
          %{"type" => "summary_text", "text" => ""}
        ]
      )

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("", 0, summary_index: 1),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert {:ok, %{content: [%Content.Thinking{text: decoded}]}} =
             Responses.decode_response(%{"output" => [item], "status" => "completed"}, %Config{})

    assert decoded == "a\n"
    assert [%Content.Thinking{text: "a\n"}] = fold(events)
  end

  test "an empty-summary item with empty deltas across parts stays verbatim" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("", 0, summary_index: 0),
        Fx.reasoning_delta("", 0, summary_index: 1),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert thinking_deltas(events) == []
    assert [%Content.Raw{type: "reasoning", data: ^item}] = fold(events)
  end

  test "an empty-summary item whose text never streamed does not become an empty summary" do
    item = Fx.reasoning_item(summary: [])

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta(""),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert [%Content.Raw{type: "reasoning", data: ^item}] = fold(events)
  end

  test "a summary part that goes backwards is refused by name" do
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:ok, _events, state} =
             Responses.decode_stream_event(
               Fx.reasoning_delta("a", 0, summary_index: 1),
               %Config{},
               state
             )

    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Responses.decode_stream_event(
               Fx.reasoning_delta("b", 0, summary_index: 0),
               %Config{},
               state
             )

    assert message =~ "summary part 0 arrived after part 1"
  end

  test "a reasoning text part that goes backwards is refused by name" do
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:ok, _events, state} =
             Responses.decode_stream_event(
               Fx.reasoning_text_delta("a", 0, content_index: 1),
               %Config{},
               state
             )

    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Responses.decode_stream_event(
               Fx.reasoning_text_delta("b", 0, content_index: 0),
               %Config{},
               state
             )

    assert message =~ "reasoning text part 0 arrived after part 1"
  end

  test "repeating a part index and moving forward are both accepted" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("b", 0, summary_index: 0),
        Fx.reasoning_delta("c", 0, summary_index: 1),
        Fx.reasoning_delta("d", 0, summary_index: 2),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "ab\nc\nd"}] = fold(events)
  end

  test "a part index the provider omits is never compared for order" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("b", 0, summary_index: nil),
        Fx.reasoning_delta("c", 0, summary_index: nil),
        Fx.reasoning_delta("d", 0, summary_index: 1),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "abc\nd"}] = fold(events)
  end

  test "a negative part index is ignored instead of raising" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("x", 0, summary_index: -1),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{text: "x"}] = thinking_deltas(events)
    assert [%Content.Thinking{text: "x"}] = fold(events)
  end

  test "a huge part index does not turn one event into a huge separator" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("x", 0, summary_index: 1_000_000_000),
        Fx.completed()
      ])

    assert [%StreamDelta.Thinking{text: text}] = thinking_deltas(events)
    assert String.ends_with?(text, "x")
    assert String.length(text) <= 65
  end

  test "a skipped part between two streamed ones counts too" do
    item =
      Fx.reasoning_item(
        summary: [
          %{"type" => "summary_text", "text" => "a"},
          %{"type" => "summary_text", "text" => ""},
          %{"type" => "summary_text", "text" => "c"}
        ]
      )

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("c", 0, summary_index: 2),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert {:ok, %{content: [%Content.Thinking{text: decoded}]}} =
             Responses.decode_response(%{"output" => [item], "status" => "completed"}, %Config{})

    assert [%Content.Thinking{text: "a\n\nc"}] = fold(events)
    assert decoded == "a\n\nc"
  end

  test "a float part index that is a whole number is accepted" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("b", 0, summary_index: 1.0),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "a\nb"}] = fold(events)
  end

  test "a summary that starts at a later part marks the separators it skipped" do
    item =
      Fx.reasoning_item(
        summary: [
          %{"type" => "summary_text", "text" => ""},
          %{"type" => "summary_text", "text" => "Checked the weather"}
        ]
      )

    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("Checked the weather", 0, summary_index: 1),
        Fx.output_item_done(item, 0),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "\nChecked the weather"}] = fold(events)
  end

  test "an interleaved reasoning text delta does not lose the summary boundary" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_text_delta("b", 0, content_index: 0),
        Fx.reasoning_delta("c", 0, summary_index: 1),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "ab\nc"}] = fold(events)
  end

  test "a part that goes backwards for one kind is refused after the other kind streamed" do
    {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:ok, _events, state} =
             Responses.decode_stream_event(
               Fx.reasoning_delta("x", 0, summary_index: 5),
               %Config{},
               state
             )

    assert {:ok, _events, state} =
             Responses.decode_stream_event(
               Fx.reasoning_text_delta("y", 0, content_index: 0),
               %Config{},
               state
             )

    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Responses.decode_stream_event(
               Fx.reasoning_delta("z", 0, summary_index: 3),
               %Config{},
               state
             )

    assert message =~ "summary part 3 arrived after part 5"
  end

  test "a backwards empty delta is a no-op, not a dead stream" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("a", 0, summary_index: 0),
        Fx.reasoning_delta("b", 0, summary_index: 1),
        Fx.reasoning_delta("", 0, summary_index: 0),
        Fx.reasoning_delta("c", 0, summary_index: 1),
        Fx.completed()
      ])

    assert [%Content.Thinking{text: "a\nbc"}] = fold(events)
  end

  test "reasoning done-text events emit nothing" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("why"),
        %{
          "type" => "response.reasoning_summary_text.done",
          "output_index" => 0,
          "item_id" => "rs_1",
          "summary_index" => 0,
          "text" => "why"
        },
        %{
          "type" => "response.reasoning_text.done",
          "output_index" => 0,
          "item_id" => "rs_1",
          "content_index" => 0,
          "text" => "why"
        },
        Fx.completed()
      ])

    refute Enum.any?(events, &match?(%StreamDelta.Raw{}, &1.delta))

    assert [
             %StreamEvent{type: :message_start},
             %StreamEvent{type: :thinking_delta},
             %StreamEvent{type: :message_delta, delta: %StreamDelta.MessageDelta{}},
             %StreamEvent{type: :message_stop}
           ] = events
  end

  test "a streamed turn encodes back exactly like the same turn decoded without streaming" do
    shapes = [
      {"one summary part", Fx.reasoning_item(), [Fx.reasoning_delta("Checked the weather")]},
      {"two summary parts",
       Fx.reasoning_item(
         summary: [
           %{"type" => "summary_text", "text" => "a"},
           %{"type" => "summary_text", "text" => "b"}
         ]
       ),
       [
         Fx.reasoning_delta("a", 0, summary_index: 0),
         Fx.reasoning_delta("b", 0, summary_index: 1)
       ]},
      {"summary only at done", Fx.reasoning_item(), []},
      {"empty summary", Fx.reasoning_item(summary: []), []}
    ]

    for {label, item, deltas} <- shapes do
      streamed = encode(assistant_request(fold(stream_events(stream_chunks(item, deltas)))))
      decoded = encode(assistant_request(decoded_content(item)))

      assert streamed.body["input"] == decoded.body["input"], label
    end
  end

  defp stream_chunks(item, deltas) do
    [
      Fx.created(),
      Fx.output_item_added(item, 0),
      deltas,
      Fx.output_item_done(item, 0),
      Fx.output_item_added(%{"type" => "message", "role" => "assistant"}, 1),
      Fx.content_part_added(%{"type" => "output_text"}, 1),
      Fx.text_delta("It is sunny", 1),
      Fx.completed()
    ]
    |> List.flatten()
  end

  defp decoded_content(item) do
    message =
      Fx.message_item("msg_1", [
        %{"type" => "output_text", "text" => "It is sunny", "annotations" => []}
      ])

    assert {:ok, %{content: content}} =
             Responses.decode_response(
               %{"output" => [item, message], "status" => "completed"},
               %Config{}
             )

    content
  end

  defp assistant_request(content) do
    text_request(
      messages: [
        %Message{role: :user, content: [%Content.Text{text: "Hello"}]},
        %Message{role: :assistant, content: content}
      ]
    )
  end

  test "a reasoning delta's part boundary does not leak between items" do
    events =
      stream_events([
        Fx.created(),
        Fx.reasoning_delta("first", 0, summary_index: 1),
        Fx.output_item_done(Fx.reasoning_item(id: "rs_1"), 0),
        Fx.reasoning_delta("second", 1, summary_index: 0),
        Fx.output_item_done(Fx.reasoning_item(id: "rs_2", encrypted_content: "enc_2"), 1),
        Fx.completed()
      ])

    # The second item starts at part 0, so it gets no leading newline; if the bound state
    # leaked from the first item, it would inherit that item's part 1.
    assert [
             %Content.Thinking{text: "\nfirst"},
             %Content.Thinking{text: "second"}
           ] = fold(events)
  end

  test "streamed failures and error events are typed errors" do
    assert {:ok, state} = Responses.init_stream(text_request(), %Config{})

    assert {:error, %Error{kind: :provider, code: "server_error"}} =
             Responses.decode_stream_event(Fx.failed_event(), %Config{}, state)

    assert {:error, %Error{kind: :provider}} =
             Responses.decode_stream_event(Fx.error_event(), %Config{}, state)
  end

  test "unknown stream events are preserved as raw deltas" do
    events = stream_events([%{"type" => "response.queued", "response" => %{}}])

    assert [
             %StreamEvent{
               type: :message_delta,
               delta: %StreamDelta.Raw{data: %{"type" => "response.queued"}}
             }
           ] =
             events
  end

  test "stream raw capture keeps every event only with capture_raw: :all" do
    config = %Config{capture_raw: :all}
    events = stream_events([Fx.created(), Fx.completed()], config)

    assert Enum.all?(events, &(&1.raw != nil))
  end

  test "capabilities describe the Responses surface" do
    assert %LlmCall.Capabilities{
             tools: true,
             builtin_tools: :passthrough,
             structured_output: :json_schema,
             image_input: %LlmCall.Capabilities.Input{inline: true, url: true, file: true},
             file_input: %LlmCall.Capabilities.Input{inline: true, url: true, file: true},
             stateful: true,
             streaming: true
           } = Responses.capabilities(text_request(), %Config{})
  end

  test "a raw system part is rejected, because instructions is a string" do
    # `instructions` has no block shape to carry a provider block, so the escape hatch is
    # refused here rather than flattened into text or crashing on a missing `:text` key.
    system = [%Content.Raw{type: "text", data: %{"text" => "tail"}}]

    assert {:error, %Error{kind: :validation, message: message}} =
             Responses.validate_request(text_request(system: system), %Config{})

    assert message =~ "raw content is not supported in a request"
  end
end

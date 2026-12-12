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

  defp decode_error(payload), do: Interactions.decode_error(payload, %Config{})

  defp run_stream(chunks) do
    assert {:ok, state} =
             Interactions.init_stream(struct(text_request(), stream: true), %Config{})

    Enum.reduce(chunks, {state, []}, fn
      "[DONE]", {state, acc} ->
        assert {:done, state} = Interactions.decode_stream_event("[DONE]", %Config{}, state)
        {state, acc}

      chunk, {state, acc} ->
        assert {:ok, events, state} = Interactions.decode_stream_event(chunk, %Config{}, state)
        {state, acc ++ events}
    end)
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

  # A tool result answers the call in the immediately preceding turn, so every test that
  # sends one builds that pair. The assistant turn carries the signature the endpoint
  # requires before a call.
  defp tool_loop(result) do
    call = %ToolCall{id: "call_1", name: "read", arguments: %{}}

    struct(text_request(),
      messages: [
        %Message{role: :user, content: [%Content.Text{text: "go"}]},
        %Message{
          role: :assistant,
          content: [%Content.Thinking{text: "why", signature: "sig"}, call]
        },
        %Message{role: :user, content: [result]}
      ]
    )
  end

  test "a function_result carries call_id, name and result" do
    result = %ToolResult{call_id: "call_1", name: "read", content: "ok", is_error: false}

    assert %{"type" => "function_result"} =
             step =
             List.last(encode(tool_loop(result)).body["input"])

    assert %{"call_id" => "call_1", "name" => "read", "result" => "ok"} = step

    # `is_error: false` is the default; pi sends the flag only when it is set.
    refute Map.has_key?(step, "is_error")
  end

  test "a function_result that failed carries is_error" do
    result = %ToolResult{call_id: "call_1", name: "read", content: "boom", is_error: true}

    assert %{"is_error" => true} = List.last(encode(tool_loop(result)).body["input"])
  end

  test "the body always writes store false, because the codec is stateless" do
    assert false == encode(text_request()).body["store"]

    assert {:error, %Error{message: message}} =
             Interactions.validate_request(
               struct(text_request(), provider_options: %{store: true}),
               %Config{}
             )

    assert message =~ "wire key"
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
          params: %{max_tokens: 65_536},
          reasoning: %LlmCall.Reasoning{effort: effort},
          tool_choice: :auto
        )

      assert %{
               "max_output_tokens" => 65_536,
               "thinking_level" => ^wire
             } = encode(request).body["generation_config"]
    end
  end

  test "a tool choice is sent only when there are tools to choose from" do
    assert %{"tool_choice" => "auto"} =
             encode(struct(text_request(), tools: [%LlmCall.ToolSpec{name: "f"}])).body[
               "generation_config"
             ]

    refute Map.has_key?(encode(text_request()).body["generation_config"] || %{}, "tool_choice")
  end

  test "a summary request becomes thinking_summaries" do
    request = struct(text_request(), reasoning: %LlmCall.Reasoning{effort: :high, summary: :auto})

    assert %{"thinking_summaries" => "auto"} = encode(request).body["generation_config"]
  end

  test "no reasoning leaves thinking_level out rather than guessing one" do
    refute Map.has_key?(encode(text_request()).body["generation_config"] || %{}, "thinking_level")
  end

  test "a request with nothing to configure omits generation_config" do
    refute Map.has_key?(encode(text_request()).body, "generation_config")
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
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.validate_request(
               tool_loop(%ToolResult{call_id: "call_1", content: "ok"}),
               %Config{}
             )

    assert message =~ "call_id and name"
  end

  test "a function_result whose call_id answers no call is refused" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.validate_request(
               tool_loop(%ToolResult{call_id: "call_9", name: "read", content: "ok"}),
               %Config{}
             )

    assert message =~ "call_9"
  end

  test "a tool result whose content is not text is refused instead of raising" do
    result = %ToolResult{
      call_id: "call_1",
      name: "read",
      content: [%Content.Image{source: {:base64, "AA=="}, media_type: "image/png"}]
    }

    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(tool_loop(result), %Config{})
  end

  test "a model is required" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(struct(text_request(), model: nil), %Config{})
  end

  test "a message with no content part is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), messages: [%Message{role: :user}]),
               %Config{}
             )
  end

  test "a builtin tool is refused rather than rendered as a function" do
    spec = %LlmCall.ToolSpec{kind: :builtin, name: "web_search"}

    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(struct(text_request(), tools: [spec]), %Config{})

    refute Interactions.capabilities(%Request{}, %Config{}).builtin_tools
  end

  test "a tool schema Gemini cannot express is refused here, not by the endpoint" do
    # The same subset `GenerateContent` enforces: this endpoint is the same host and the
    # same `v1beta`, so a schema that one would refuse is not one to send from the other.
    for parameters <- [
          %{"additionalProperties" => false},
          %{"type" => "object", "properties" => %{"a" => %{"type" => "string"}}},
          %{"$ref" => "#/x"},
          %{"oneOf" => []},
          %{"const" => 1},
          %{"not" => %{}},
          "not a map"
        ] do
      spec = %LlmCall.ToolSpec{name: "f", parameters: parameters}

      assert {:error, %Error{kind: :validation, message: message}} =
               Interactions.validate_request(struct(text_request(), tools: [spec]), %Config{}),
             "expected #{inspect(parameters)} to be refused"

      assert message =~ "gemini_interactions"
    end
  end

  test "a tool schema in Gemini's dialect is accepted" do
    parameters = %{
      "type" => "OBJECT",
      "properties" => %{"city" => %{"type" => "STRING"}},
      "required" => ["city"]
    }

    spec = %LlmCall.ToolSpec{name: "f", parameters: parameters}

    assert %{"parameters" => ^parameters} =
             encode(struct(text_request(), tools: [spec])).body["tools"] |> hd()
  end

  test "an output modality the protocol does not carry is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), modalities: [:image]),
               %Config{}
             )
  end

  test "params that are not a map are refused, not raised on" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.encode_request(text_request(params: nil), %Config{})

    assert message =~ "params must be a map"
  end

  test "provider_options that are not a map are refused, not raised on" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.encode_request(text_request(provider_options: nil), %Config{})

    assert message =~ "provider_options must be a map"
  end

  test "a tool that is not a ToolSpec struct is refused, not raised on" do
    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.encode_request(text_request(tools: [1]), %Config{})

    assert message =~ "must be LlmCall.ToolSpec structs"
  end

  test "a decoded tool response replays as an assistant turn without help" do
    reply = LlmCall.Fixtures.GeminiInteractions.tool_response()

    assert {:ok, %LlmCall.Response{content: content}} =
             Interactions.decode_response(reply, %Config{})

    request =
      struct(text_request(),
        messages: [
          %Message{role: :user, content: [%Content.Text{text: "read a.txt"}]},
          %Message{role: :assistant, content: content},
          %Message{
            role: :user,
            content: [%ToolResult{call_id: "call_1", name: "read", content: "ok"}]
          }
        ]
      )

    assert :ok == Interactions.validate_request(request, %Config{})
  end

  test "an unknown thought_signature value is refused" do
    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(
               struct(text_request(), provider_options: %{thought_signature: :maybe}),
               %Config{}
             )
  end

  test "a reasoning budget the endpoint cannot carry is refused" do
    request = struct(text_request(), reasoning: %LlmCall.Reasoning{budget_tokens: 1024})

    assert {:error, %Error{kind: :validation}} =
             Interactions.validate_request(request, %Config{})
  end

  test "a monthly allowance is exhausted, not retryable, and says which period" do
    payload = %{
      "error" => %{
        "code" => 429,
        "status" => "RESOURCE_EXHAUSTED",
        "message" => "reached your monthly allowance",
        "details" => [
          %{
            "@type" => "type.googleapis.com/google.rpc.QuotaFailure",
            "violations" => [%{"quotaId" => "GenerateRequestsPerMonthPerUser"}]
          }
        ]
      }
    }

    assert %Error{reason: {:quota_exhausted, :monthly}, retryable?: false, status: nil} =
             decode_error(payload)
  end

  test "each period keeps its own atom" do
    for {quota_id, period} <- [
          {"Per30Days", :per_30_days},
          {"Week", :weekly},
          {"PerDay", :daily}
        ] do
      payload = %{
        "error" => %{
          "code" => 429,
          "message" => "quota",
          "details" => [%{"violations" => [%{"quotaId" => quota_id}]}]
        }
      }

      assert %Error{reason: {:quota_exhausted, ^period}} = decode_error(payload)
    end
  end

  test "a zero quotaValue means the model is not on this plan" do
    for value <- [0, "0"] do
      payload = %{
        "error" => %{
          "code" => 429,
          "message" => "quota",
          "details" => [
            %{
              "@type" => "type.googleapis.com/google.rpc.QuotaFailure",
              "violations" => [%{"quotaId" => "PerMonth", "quotaValue" => value}]
            }
          ]
        }
      }

      assert %Error{reason: :model_not_on_plan, retryable?: false} = decode_error(payload)
    end
  end

  test "a tier-upgrade text with no retry hint means the model is not on this plan" do
    payload = %{"error" => %{"code" => 429, "message" => "Please upgrade your tier"}}

    assert %Error{reason: :model_not_on_plan} = decode_error(payload)
  end

  test "a tier-upgrade text that asks for a retry is an allowance, not a missing plan" do
    payload = %{
      "error" => %{
        "code" => 429,
        "message" => "Please upgrade your tier. Please retry in 30s",
        "details" => [%{"violations" => [%{"quotaId" => "PerMonth"}]}]
      }
    }

    assert %Error{reason: {:quota_exhausted, :monthly}} = decode_error(payload)
  end

  test "a zero limit named in the message means the model is not on this plan" do
    payload = %{
      "error" => %{
        "code" => 429,
        "message" =>
          "rate limit exceeded for model gemini-4-hydrogen (limit: 0 requests per month)"
      }
    }

    assert %Error{reason: :model_not_on_plan} = decode_error(payload)
  end

  test "a model that is not served per user quota is not on the plan" do
    payload = %{
      "error" => %{
        "code" => 400,
        "message" => "This model is not supported for per-user quota"
      }
    }

    assert %Error{reason: :model_not_on_plan} = decode_error(payload)
  end

  test "a model the request does not support is not on the plan either" do
    payload = %{
      "error" => %{"code" => 400, "message" => "gemini-4-neon isn't supported for this request"}
    }

    assert %Error{reason: :model_not_on_plan} = decode_error(payload)
  end

  test "an insufficient scope asks for re-consent" do
    payload = %{
      "error" => %{
        "code" => 403,
        "status" => "PERMISSION_DENIED",
        "message" => "ACCESS_TOKEN_SCOPE_INSUFFICIENT"
      }
    }

    assert %Error{reason: :reauthentication_required, retryable?: false} = decode_error(payload)
  end

  test "ErrorInfo names the insufficient scope when the message does not" do
    payload = %{
      "error" => %{
        "code" => 403,
        "message" => "Permission denied",
        "details" => [
          %{
            "@type" => "type.googleapis.com/google.rpc.ErrorInfo",
            "reason" => "ACCESS_TOKEN_SCOPE_INSUFFICIENT"
          }
        ]
      }
    }

    assert %Error{reason: :reauthentication_required} = decode_error(payload)
  end

  test "a 401 in the body asks for re-consent too" do
    assert %Error{reason: :reauthentication_required} =
             decode_error(%{"error" => %{"code" => 401, "message" => "Request had invalid auth"}})
  end

  test "a 401 that arrives as an array of statuses asks for re-consent" do
    assert %Error{reason: :reauthentication_required} =
             decode_error([
               %{"error" => %{"code" => 401, "message" => "Request had invalid auth"}}
             ])
  end

  test "a disabled project is a plan that is unavailable, not a model that is missing" do
    payload = %{
      "error" => %{
        "code" => 403,
        "message" => "The project is disabled",
        "details" => [
          %{
            "@type" => "type.googleapis.com/google.rpc.ErrorInfo",
            "reason" => "SERVICE_DISABLED"
          }
        ]
      }
    }

    assert %Error{reason: :plan_unavailable, retryable?: false} = decode_error(payload)
  end

  test "an account with no eligible plan is reported as such" do
    for code <- [402, 403] do
      assert %Error{reason: :plan_unavailable} =
               decode_error(%{"error" => %{"code" => code, "message" => "Permission denied"}})
    end
  end

  test "a plain 429 stays reason-free and retryable" do
    payload = %{
      "error" => %{"code" => 429, "status" => "RESOURCE_EXHAUSTED", "message" => "slow down"}
    }

    assert %Error{reason: nil, retryable?: true, code: "RESOURCE_EXHAUSTED"} =
             decode_error(payload)
  end

  test "a body that is not an error envelope does not raise" do
    assert %Error{kind: :invalid_response, reason: nil} =
             decode_error("<html>502 Bad Gateway</html>")
  end

  test "a violation that is not an object is reported, not raised on" do
    payload = %{
      "error" => %{
        "code" => 429,
        "status" => "RESOURCE_EXHAUSTED",
        "message" => "quota",
        "details" => [%{"violations" => ["not-a-map", 42]}]
      }
    }

    assert %Error{kind: :provider, reason: nil} = decode_error(payload)
  end

  test "a quota field that is not an object is reported, not raised on" do
    payload = %{
      "error" => %{
        "code" => 429,
        "message" => "quota",
        "details" => [%{"violations" => [%{"quotaId" => "PerMonth", "quota" => "zero"}]}]
      }
    }

    # The quotaId still reads, so the period verdict survives; only the limit is unusable.
    assert %Error{reason: {:quota_exhausted, :monthly}} = decode_error(payload)
  end

  test "an unrecognized payload with malformed details is reported, not raised on" do
    payload = %{"error" => %{"message" => 123, "details" => [%{"violations" => ["x"]}]}}

    assert %Error{kind: :invalid_response} = decode_error(payload)
  end

  test "an incomplete_details field that is not an object decodes without a verdict" do
    payload = %{
      "interaction" => %{
        "id" => "i1",
        "status" => "incomplete",
        "incomplete_details" => "max_output_tokens",
        "steps" => []
      }
    }

    assert {:ok, %LlmCall.Response{stop_reason: :unknown}} =
             Interactions.decode_response(payload, %Config{})
  end

  test "an index-less step frame keeps its payload rather than opening a block" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "step" => %{"type" => "thought"}},
        %{
          "event_type" => "step.start",
          "step" => %{"type" => "function_call", "id" => "c1", "name" => "f"}
        },
        %{"event_type" => "step.stop", "step" => %{"id" => "c1", "name" => "f"}},
        "[DONE]"
      ])

    # `nil` is a legal map key, so tracking both starts under it would let the stop close
    # the wrong block. Neither opens one, and the stop has nothing to close.
    assert Enum.map(events, & &1.type) == [:message_delta, :message_delta]
  end

  test "an image in an assistant turn says where images belong" do
    request = %Request{
      model: "gemini-4-hydrogen",
      messages: [
        %Message{
          role: :assistant,
          content: [%Content.Image{source: {:base64, "AAA"}, media_type: "image/png"}]
        }
      ]
    }

    assert {:error, %Error{kind: :validation, message: message}} =
             Interactions.encode_request(request, %Config{})

    assert message =~ "belongs to a user turn"
  end

  test "step.start opens content, step.delta carries text, step.stop closes it" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "model_output"}},
        %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{"type" => "text", "text" => "Hi"}
        },
        %{"event_type" => "step.stop", "index" => 0},
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{type: :content_start, index: 0},
             %LlmCall.StreamEvent{type: :text_delta, delta: %{text: "Hi"}},
             %LlmCall.StreamEvent{type: :content_stop, index: 0}
           ] = events
  end

  test "a thought summary and its signature both arrive as thinking deltas" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}},
        %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{
            "type" => "thought_summary",
            "content" => %{"type" => "text", "text" => "hm"}
          }
        },
        %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{"type" => "thought_signature", "signature" => "sig"}
        },
        "[DONE]"
      ])

    thinking =
      for %LlmCall.StreamEvent{type: :thinking_delta, delta: delta} <- events, do: delta

    assert [%{text: "hm", signature: nil}, %{text: "", signature: "sig"}] = thinking
  end

  test "a function call opens a tool call and its argument deltas accumulate" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.start",
          "index" => 0,
          "step" => %{"type" => "function_call", "id" => "call_1", "name" => "read"}
        },
        %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{"type" => "arguments_delta", "arguments" => ~s"{\"path\":"}
        },
        %{"event_type" => "step.stop", "index" => 0},
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{type: :tool_call_start, delta: %{id: "call_1", name: "read"}},
             %LlmCall.StreamEvent{type: :tool_call_delta, delta: %{arguments: ~s({"path":)}},
             %LlmCall.StreamEvent{type: :tool_call_stop}
           ] = events
  end

  test "a step that names itself only when it stops is not lost" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "function_call"}},
        %{
          "event_type" => "step.stop",
          "index" => 0,
          "step" => %{"type" => "function_call", "id" => "call_2", "name" => "write"}
        },
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{type: :tool_call_start, delta: %{id: nil, name: nil}},
             %LlmCall.StreamEvent{type: :tool_call_delta, delta: %{id: "call_2", name: "write"}},
             %LlmCall.StreamEvent{type: :tool_call_stop}
           ] = events
  end

  test "interaction.completed carries the stop reason and the usage once" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "interaction.completed",
          "interaction" => %{
            "id" => "intq_1",
            "status" => "completed",
            "usage" => %{
              "total_input_tokens" => 10,
              "total_cached_tokens" => 4,
              "total_output_tokens" => 20,
              "total_thought_tokens" => 7,
              "total_tokens" => 30
            }
          }
        },
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{
               type: :message_delta,
               delta: %{
                 stop_reason: :end_turn,
                 usage: %{
                   input_tokens: 10,
                   output_tokens: 20,
                   cache_read_tokens: 4,
                   reasoning_tokens: 7,
                   total_tokens: 30
                 }
               }
             },
             %LlmCall.StreamEvent{type: :message_stop}
           ] = events
  end

  test "requires_action stops with tool calls and incomplete without a cause is unknown" do
    assert {_state, [%{delta: %{stop_reason: :tool_calls}}, %{type: :message_stop}]} =
             run_stream([
               %{
                 "event_type" => "interaction.completed",
                 "interaction" => %{"status" => "requires_action"}
               }
             ])

    assert {_state, [%{delta: %{stop_reason: :unknown}}, %{type: :message_stop}]} =
             run_stream([
               %{
                 "event_type" => "interaction.completed",
                 "interaction" => %{"status" => "incomplete"}
               }
             ])
  end

  test "an incomplete interaction that names a token cause stops at max_tokens" do
    assert {_state, [%{delta: %{stop_reason: :max_tokens}}, %{type: :message_stop}]} =
             run_stream([
               %{
                 "event_type" => "interaction.completed",
                 "interaction" => %{
                   "status" => "incomplete",
                   "incomplete_details" => %{"reason" => "max_output_tokens"}
                 }
               }
             ])
  end

  test "a stream that ends without [DONE] is an invalid response" do
    {state, _events} = run_stream([%{"event_type" => "step.stop", "index" => 0}])

    assert {:error, %Error{kind: :invalid_response}} =
             Interactions.finish_stream(state, %Config{})
  end

  test "a completed interaction is not truncated just because [DONE] never came" do
    {state, _events} =
      run_stream([
        %{"event_type" => "interaction.completed", "interaction" => %{"status" => "completed"}}
      ])

    assert {:ok, [], _state} = Interactions.finish_stream(state, %Config{})
  end

  test "an error event without a type discriminator is not dropped" do
    assert {:error, %Error{kind: :provider}} =
             Interactions.decode_stream_event(
               %{"error" => %{"message" => "boom"}},
               %Config{},
               elem(Interactions.init_stream(struct(text_request(), stream: true), %Config{}), 1)
             )
  end

  test "a step the codec does not model arrives as raw and closes nothing" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "citation"}},
        %{"event_type" => "step.stop", "index" => 0},
        "[DONE]"
      ])

    assert [%LlmCall.StreamEvent{type: :message_delta, delta: %LlmCall.StreamDelta.Raw{}}] =
             events
  end

  test "a tool call stop carries a tool-call delta, as the event contract says" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.start",
          "index" => 0,
          "step" => %{"type" => "function_call", "id" => "call_1", "name" => "read"}
        },
        %{"event_type" => "step.stop", "index" => 0},
        "[DONE]"
      ])

    assert %LlmCall.StreamEvent{type: :tool_call_stop, delta: %LlmCall.StreamDelta.ToolCall{}} =
             List.last(events)
  end

  test "a delta the codec does not model arrives as raw, never as silence" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.delta", "index" => 0, "delta" => %{"type" => "citation"}},
        "[DONE]"
      ])

    assert [%LlmCall.StreamEvent{type: :message_delta, delta: %LlmCall.StreamDelta.Raw{}}] =
             events
  end

  test "an error event becomes a typed error" do
    assert {:error, %Error{kind: :provider}} =
             Interactions.decode_stream_event(
               %{"event_type" => "error", "error" => %{"message" => "boom", "code" => 500}},
               %Config{},
               elem(Interactions.init_stream(struct(text_request(), stream: true), %Config{}), 1)
             )
  end

  test "a completed interaction decodes into text, thinking, usage and a stop reason" do
    payload = %{
      "interaction" => %{
        "id" => "intq_1",
        "status" => "completed",
        "steps" => [
          %{
            "type" => "thought",
            "signature" => "sig",
            "summary" => [%{"type" => "text", "text" => "why"}]
          },
          %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "answer"}]}
        ],
        "usage" => %{"total_input_tokens" => 3, "total_output_tokens" => 5, "total_tokens" => 8}
      }
    }

    assert {:ok, %LlmCall.Response{} = response} =
             Interactions.decode_response(payload, %Config{})

    assert [%Content.Thinking{text: "why", signature: "sig"}, %Content.Text{text: "answer"}] =
             response.content

    assert %{input_tokens: 3, output_tokens: 5, total_tokens: 8} = response.usage
    assert :end_turn == response.stop_reason
    assert "intq_1" == response.id
  end

  test "a function_call step decodes to a tool call with an object as its arguments" do
    payload = %{
      "interaction" => %{
        "status" => "requires_action",
        "steps" => [
          %{
            "type" => "function_call",
            "id" => "call_1",
            "name" => "read",
            "arguments" => %{"path" => "a.txt"}
          }
        ]
      }
    }

    assert {:ok, %{content: [%ToolCall{} = call], stop_reason: :tool_calls}} =
             Interactions.decode_response(payload, %Config{})

    assert %{id: "call_1", name: "read", arguments: %{"path" => "a.txt"}, raw_arguments: nil} =
             call
  end

  test "a step the codec does not model round-trips as raw" do
    payload = %{
      "interaction" => %{
        "status" => "completed",
        "steps" => [%{"type" => "citation", "uri" => "https://example.com"}]
      }
    }

    assert {:ok, %{content: [%Content.Raw{type: "citation"} = raw]}} =
             Interactions.decode_response(payload, %Config{})

    assert %{"uri" => "https://example.com"} = raw.data
  end

  test "a body with no interaction is an invalid response, not a fabricated one" do
    assert {:error, %Error{kind: :invalid_response}} =
             Interactions.decode_response(%{"not" => "an interaction"}, %Config{})
  end

  test "raw is captured only when the policy asks for it" do
    payload = %{"interaction" => %{"status" => "completed", "steps" => []}}

    assert {:ok, %{raw: nil}} = Interactions.decode_response(payload, %Config{})

    assert {:ok, %{raw: ^payload}} =
             Interactions.decode_response(payload, Config.new(capture_raw: :response))
  end

  test "a thought whose signature arrives on step.start keeps it" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.start",
          "index" => 0,
          "step" => %{"type" => "thought", "signature" => "sig-on-start"}
        },
        "[DONE]"
      ])

    # `content_start` carries no delta, so the signature rides the documented separate
    # event: a `thinking_delta` whose `text` is `""`. Dropping it leaves a thought that
    # cannot be replayed, because `validate_request/2` then refuses the call after it.
    assert [
             %LlmCall.StreamEvent{type: :content_start, index: 0},
             %LlmCall.StreamEvent{
               type: :thinking_delta,
               delta: %{text: "", signature: "sig-on-start"}
             }
           ] = events
  end

  test "a stream that ends at [DONE] without interaction.completed is an error" do
    assert {:ok, state} =
             Interactions.init_stream(struct(text_request(), stream: true), %Config{})

    assert {:ok, _events, state} =
             Interactions.decode_stream_event(
               %{
                 "event_type" => "step.start",
                 "index" => 0,
                 "step" => %{"type" => "model_output"}
               },
               %Config{},
               state
             )

    assert {:done, state} = Interactions.decode_stream_event("[DONE]", %Config{}, state)

    # `interaction.completed` carries the usage, the stop reason and the id. A stream
    # that never got it was cut short, and reporting it as a finished turn would hand
    # back a response with none of the three.
    assert {:error, %Error{kind: :invalid_response, message: message}} =
             Interactions.finish_stream(state, %Config{})

    assert message =~ "interaction.completed"
  end

  test "interaction.completed closes a block whose step.stop never arrived" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "model_output"}},
        %{
          "event_type" => "interaction.completed",
          "interaction" => %{"id" => "i1", "status" => "completed"}
        },
        "[DONE]"
      ])

    assert Enum.map(events, & &1.type) ==
             [:content_start, :content_stop, :message_delta, :message_stop]
  end

  test "an interaction status this protocol does not name is an error" do
    payload = %{"interaction" => %{"id" => "i1", "status" => "failed", "steps" => []}}

    assert {:ok, %LlmCall.Response{stop_reason: :error}} =
             Interactions.decode_response(payload, %Config{})
  end

  test "an interaction with no status at all keeps :unknown" do
    payload = %{"interaction" => %{"id" => "i1", "steps" => []}}

    assert {:ok, %LlmCall.Response{stop_reason: :unknown}} =
             Interactions.decode_response(payload, %Config{})
  end

  test "a delta for an index that was never started stays raw" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.delta",
          "index" => 3,
          "delta" => %{"type" => "text", "text" => "Hi"}
        },
        "[DONE]"
      ])

    # Nothing opened index 3, so there is no block to fold a typed delta into. The
    # payload still has to reach the caller, which is what a raw event is for.
    assert [%LlmCall.StreamEvent{type: :message_delta, delta: %LlmCall.StreamDelta.Raw{}}] =
             events
  end

  test "a delta whose type does not match the open block stays raw" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.start",
          "index" => 0,
          "step" => %{"type" => "function_call", "id" => "c1", "name" => "f"}
        },
        %{
          "event_type" => "step.delta",
          "index" => 0,
          "delta" => %{"type" => "text", "text" => "Hi"}
        },
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{type: :tool_call_start},
             %LlmCall.StreamEvent{type: :message_delta, delta: %LlmCall.StreamDelta.Raw{}}
           ] = events
  end

  test "an incomplete interaction that names a content-policy cause stops at a content filter" do
    for reason <- ~w(SAFETY RECITATION LANGUAGE BLOCKLIST PROHIBITED_CONTENT SPII) do
      interaction = %{
        "id" => "i1",
        "status" => "incomplete",
        "steps" => [],
        "incomplete_details" => %{"reason" => reason}
      }

      assert {:ok, %LlmCall.Response{stop_reason: :content_filter}} =
               Interactions.decode_response(%{"interaction" => interaction}, %Config{})

      assert {_state, [%{delta: %{stop_reason: :content_filter}}, %{type: :message_stop}]} =
               run_stream([
                 %{"event_type" => "interaction.completed", "interaction" => interaction}
               ])
    end
  end

  test "an incomplete interaction that names a failed generation is an error" do
    for reason <- ~w(MALFORMED_FUNCTION_CALL UNEXPECTED_TOOL_CALL TOO_MANY_TOOL_CALLS) do
      interaction = %{
        "id" => "i1",
        "status" => "incomplete",
        "steps" => [],
        "incomplete_details" => %{"reason" => reason}
      }

      assert {:ok, %LlmCall.Response{stop_reason: :error}} =
               Interactions.decode_response(%{"interaction" => interaction}, %Config{})

      assert {_state, [%{delta: %{stop_reason: :error}}, %{type: :message_stop}]} =
               run_stream([
                 %{"event_type" => "interaction.completed", "interaction" => interaction}
               ])
    end
  end

  test "an incomplete interaction with no cause reads as unknown on both paths" do
    interaction = %{"id" => "i1", "status" => "incomplete", "steps" => []}

    assert {:ok, %LlmCall.Response{stop_reason: :unknown}} =
             Interactions.decode_response(%{"interaction" => interaction}, %Config{})

    assert {_state, [%{delta: %{stop_reason: :unknown}}, %{type: :message_stop}]} =
             run_stream([
               %{"event_type" => "interaction.completed", "interaction" => interaction}
             ])
  end

  test "a call delivered whole on step.stop keeps its object arguments" do
    {_state, events} =
      run_stream([
        %{
          "event_type" => "step.start",
          "index" => 0,
          "step" => %{"type" => "function_call", "id" => "call_1", "name" => "read"}
        },
        %{
          "event_type" => "step.stop",
          "index" => 0,
          "step" => %{
            "type" => "function_call",
            "id" => "call_1",
            "name" => "read",
            "arguments" => %{"path" => "a.txt"}
          }
        },
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{type: :tool_call_start},
             %LlmCall.StreamEvent{type: :tool_call_delta, delta: %{arguments: arguments}},
             %LlmCall.StreamEvent{type: :tool_call_stop}
           ] = events

    assert {:ok, %{"path" => "a.txt"}} = LlmCall.JSON.decode(%Config{}.json, arguments)
  end

  test "an event type the codec does not model arrives as raw, never as silence" do
    {_state, events} =
      run_stream([
        %{"event_type" => "step.thought", "index" => 0, "thought" => %{"text" => "hm"}},
        "[DONE]"
      ])

    assert [
             %LlmCall.StreamEvent{
               type: :message_delta,
               delta: %LlmCall.StreamDelta.Raw{data: %{"event_type" => "step.thought"}}
             }
           ] = events
  end
end

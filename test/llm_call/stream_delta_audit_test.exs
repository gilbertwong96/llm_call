defmodule LlmCall.StreamDeltaAuditTest do
  @moduledoc """
  Enumerates every provider field in a streaming chunk and proves it reaches a
  canonical event, or is listed as an ignored envelope/echo field.

  Same method as `LlmCall.DecodePathAuditTest`, applied to the streaming path:
  delete one meaningful provider leaf from one chunk (`nil`, `""`, `%{}`, and `[]`
  leaves are skipped, since removing them can never change an event), decode the
  whole stream again, and compare `{type, delta, index}` for every event.

  The deltas are the point: `StreamDelta.Text.text`, `.Thinking.text`/`.signature`/`.id`,
  `.ToolCall.id`/`.name`/`.arguments`/`.index`, `.MessageDelta.stop_reason`/`.usage`,
  `.MessageStart.id`/`.model`, and `StreamEvent.index` each have to be filled from
  somewhere. A field this test reports as ignored is either an echo (`choices[].index`,
  `candidates[].index`), a discriminator (`tool_calls[].type`, `content_block.type`), or a
  bug — `id`/`model` are ignored only for the codecs that do not map them (OpenAI Chat,
  Gemini), not because the IR cannot carry them.

  Deleting any single field must not raise: a provider may omit any optional key.
  """

  use ExUnit.Case, async: true

  alias LlmCall.{Config, Content, Message, Request}

  defp cases do
    [
      %{
        name: :openai_text,
        codec: LlmCall.Dialect.OpenAI.Chat,
        model: "gpt-4o",
        chunks: LlmCall.Fixtures.OpenAIChat.text_chunks(),
        ignored: [
          # stream-level metadata: the IR has no response id/model on an event
          {0, ["id"]},
          {0, ["model"]},
          {1, ["id"]},
          {1, ["model"]},
          # choice index echo: events are keyed by the choice they came from
          {2, ["choices", "index"]}
        ]
      },
      %{
        name: :openai_tool_calls,
        codec: LlmCall.Dialect.OpenAI.Chat,
        model: "gpt-4o",
        chunks: LlmCall.Fixtures.OpenAIChat.tool_call_chunks(),
        ignored: [
          {0, ["id"]},
          {0, ["model"]},
          # the fixture's tool-call index equals the choice index, so deleting it
          # falls back to the same value; a differing case is pinned in the
          # protocol suite
          {1, ["choices", "delta", "tool_calls", "index"]},
          {1, ["choices", "delta", "tool_calls", "type"]},
          {1, ["choices", "index"]},
          {2, ["choices", "delta", "tool_calls", "index"]},
          {2, ["choices", "index"]},
          {3, ["choices", "index"]}
        ]
      },
      %{
        name: :openai_usage,
        codec: LlmCall.Dialect.OpenAI.Chat,
        model: "gpt-4o",
        chunks: LlmCall.Fixtures.OpenAIChat.usage_split_chunks(),
        ignored: [{0, ["choices", "index"]}]
      },
      %{
        name: :anthropic_text,
        codec: LlmCall.Dialect.Anthropic.Messages,
        model: "claude",
        chunks: LlmCall.Fixtures.AnthropicMessages.text_stream(),
        ignored: [
          # the later message_delta overwrites output_tokens; input_tokens is
          # load-bearing and is asserted in the protocol suite
          {0, ["message", "usage", "output_tokens"]},
          # block envelope; the deltas carry the text
          {1, ["content_block"]},
          {1, ["content_block", "type"]}
        ]
      },
      %{
        name: :anthropic_tool_calls,
        codec: LlmCall.Dialect.Anthropic.Messages,
        model: "claude",
        chunks: LlmCall.Fixtures.AnthropicMessages.tool_stream(),
        ignored: [
          {0, ["message", "usage", "output_tokens"]}
        ]
      },
      %{
        name: :anthropic_thinking,
        codec: LlmCall.Dialect.Anthropic.Messages,
        model: "claude",
        chunks: LlmCall.Fixtures.AnthropicMessages.thinking_stream(),
        ignored: [
          # this fixture has no message_delta, so the merged usage never surfaces;
          # the protocol suite's "a later usage delta keeps fields it omits" case
          # pins the merge
          {0, ["message", "usage"]},
          {0, ["message", "usage", "input_tokens"]},
          {0, ["message", "usage", "output_tokens"]},
          {1, ["content_block"]},
          {1, ["content_block", "type"]}
        ]
      },
      %{
        name: :gemini_text,
        codec: LlmCall.Dialect.Gemini.GenerateContent,
        model: "gemini-2.5-pro",
        chunks: LlmCall.Fixtures.GeminiGenerateContent.text_chunks(),
        ignored: [
          {0, ["candidates", "content", "role"]},
          {0, ["candidates", "index"]},
          {1, ["candidates", "content", "role"]},
          {1, ["candidates", "index"]},
          {2, ["candidates", "index"]},
          {2, ["modelVersion"]},
          {2, ["responseId"]}
        ]
      },
      %{
        name: :gemini_tool_calls,
        codec: LlmCall.Dialect.Gemini.GenerateContent,
        model: "gemini-2.5-pro",
        chunks: LlmCall.Fixtures.GeminiGenerateContent.tool_chunks(),
        ignored: [{0, ["candidates", "content", "role"]}, {0, ["candidates", "index"]}]
      },
      %{
        name: :openai_responses_text,
        codec: LlmCall.Dialect.OpenAI.Responses,
        model: "gpt-4.1",
        chunks: [
          %{"type" => "response.created"},
          %{
            "type" => "response.output_item.added",
            "output_index" => 0,
            "item" => %{"type" => "message"}
          },
          %{
            "type" => "response.content_part.added",
            "output_index" => 0,
            "part" => %{"type" => "output_text"}
          },
          %{"type" => "response.output_text.delta", "output_index" => 0, "delta" => "Hello"},
          %{"type" => "response.content_part.done", "output_index" => 0},
          %{
            "type" => "response.completed",
            "response" => %{
              "status" => "completed",
              "usage" => %{"input_tokens" => 1, "output_tokens" => 2, "total_tokens" => 3}
            }
          }
        ],
        ignored: [
          # a message item emitted no event, so its own fields are not read
          {1, ["output_index"]},
          {1, ["item"]},
          {1, ["item", "type"]},
          # the part's type is not consulted; the event itself starts the block
          {2, ["part"]},
          {2, ["part", "type"]}
        ]
      },
      %{
        name: :openai_responses_tool_calls,
        codec: LlmCall.Dialect.OpenAI.Responses,
        model: "gpt-4.1",
        chunks: [
          %{"type" => "response.created"},
          %{
            "type" => "response.output_item.added",
            "output_index" => 0,
            "item" => %{"type" => "function_call", "call_id" => "call_1", "name" => "f"}
          },
          %{
            "type" => "response.function_call_arguments.delta",
            "output_index" => 0,
            "delta" => "{"
          },
          %{
            "type" => "response.function_call_arguments.done",
            "output_index" => 0,
            "call_id" => "call_1",
            "name" => "f",
            "arguments" => "{}"
          },
          %{
            "type" => "response.output_item.done",
            "output_index" => 0,
            "item" => %{"type" => "function_call"}
          },
          %{
            "type" => "response.completed",
            "response" => %{"status" => "completed"}
          }
        ],
        ignored: [
          # the tool was already stopped by arguments.done
          {4, ["output_index"]},
          {4, ["item"]},
          {4, ["item", "type"]},
          # a function call already decided :tool_calls
          {5, ["response"]},
          {5, ["response", "status"]}
        ]
      },
      %{
        name: :openai_responses_reasoning,
        codec: LlmCall.Dialect.OpenAI.Responses,
        model: "gpt-4.1",
        chunks: [
          %{"type" => "response.created"},
          %{
            "type" => "response.output_item.added",
            "output_index" => 0,
            "item" => %{"type" => "reasoning"}
          },
          %{
            "type" => "response.reasoning_summary_text.delta",
            "output_index" => 0,
            "item_id" => "rs_1",
            "summary_index" => 0,
            "delta" => "why"
          },
          %{
            "type" => "response.output_item.done",
            "output_index" => 0,
            "item" => %{
              "type" => "reasoning",
              "id" => "rs_1",
              "summary" => [%{"type" => "summary_text", "text" => "why"}],
              "encrypted_content" => "enc_1"
            }
          },
          %{"type" => "response.completed", "response" => %{"status" => "completed"}}
        ],
        ignored: [
          # a reasoning item emits no event on its own
          {1, ["output_index"]},
          {1, ["item"]},
          {1, ["item", "type"]},
          # a single summary part has no boundary to mark
          {2, ["summary_index"]},
          # the text was streamed, so the item's own summary is not re-read
          {3, ["item", "summary"]},
          {3, ["item", "summary", "type"]},
          {3, ["item", "summary", "text"]}
        ]
      },
      %{
        name: :gemini_thought,
        codec: LlmCall.Dialect.Gemini.GenerateContent,
        model: "gemini-2.5-pro",
        chunks: [LlmCall.Fixtures.GeminiGenerateContent.thought_chunk()],
        ignored: [{0, ["candidates", "content", "role"]}, {0, ["candidates", "index"]}]
      }
    ]
  end

  defp run(codec, model, chunks) do
    request = %Request{
      model: model,
      stream: true,
      params: %{max_tokens: 8},
      messages: [%Message{role: :user, content: [%Content.Text{text: "hi"}]}]
    }

    with {:ok, state} <- codec.init_stream(request, %Config{}),
         {:ok, events, state} <- decode_chunks(codec, chunks, state) do
      finish(codec, events, state)
    end
  end

  defp decode_chunks(codec, chunks, state) do
    result =
      Enum.reduce_while(chunks, {[], state}, fn chunk, {events, state} ->
        case codec.decode_stream_event(chunk, %Config{}, state) do
          {:ok, new_events, next} -> {:cont, {events ++ new_events, next}}
          {:done, next} -> {:halt, {events, next}}
          # An error return must reach the caller: "never raises" is only half the claim,
          # and swallowing an {:error, _} here made this audit unable to fail on a codec
          # that rejects a chunk it should tolerate.
          {:error, %LlmCall.Error{} = error} -> {:halt, {:failure, error}}
        end
      end)

    case result do
      {:failure, error} -> {:error, error}
      {events, state} -> {:ok, events, state}
    end
  end

  defp finish(codec, events, state) do
    case codec.finish_stream(state, %Config{}) do
      {:ok, tail, _state} ->
        {:ok, Enum.map(events ++ tail, &{&1.type, &1.delta, &1.index})}

      # Deleting the terminal chunk's own discriminator legitimately turns a complete
      # stream into a truncated one, which this contract reports as an error. The events
      # decoded so far still stand; the claim under test is that nothing raises.
      {:error, %LlmCall.Error{kind: :invalid_response}} ->
        {:ok, Enum.map(events, &{&1.type, &1.delta, &1.index})}

      other ->
        other
    end
  end

  defp paths(value), do: do_paths(value, [])

  defp do_paths(map, prefix) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn {key, child} ->
      if meaningful?(child), do: [prefix ++ [key] | do_paths(child, prefix ++ [key])], else: []
    end)
  end

  defp do_paths(list, prefix) when is_list(list), do: Enum.flat_map(list, &do_paths(&1, prefix))
  defp do_paths(_value, _prefix), do: []

  defp meaningful?(nil), do: false
  defp meaningful?(value) when is_map(value) and not is_struct(value), do: map_size(value) > 0
  defp meaningful?([]), do: false
  defp meaningful?(""), do: false
  defp meaningful?(_value), do: true

  defp delete_at(value, [key]) when is_map(value), do: Map.delete(value, key)

  defp delete_at(value, [key | rest]) when is_map(value) do
    case Map.fetch(value, key) do
      {:ok, child} -> Map.put(value, key, delete_at(child, rest))
      :error -> value
    end
  end

  defp delete_at(value, path) when is_list(value), do: Enum.map(value, &delete_at(&1, path))

  test "every chunk field reaches an event, or is ignored for a documented reason" do
    for %{name: name, codec: codec, model: model, chunks: chunks, ignored: allowed} <- cases() do
      {:ok, baseline} = run(codec, model, chunks)

      ignored =
        for {chunk, index} <- Enum.with_index(chunks),
            path <- paths(chunk),
            mutated = List.replace_at(chunks, index, delete_at(chunk, path)),
            match?({:ok, ^baseline}, run(codec, model, mutated)),
            do: {index, path}

      assert Enum.sort(ignored) == Enum.sort(allowed),
             """
             #{name}: chunk fields that do not reach a canonical event changed.

             not mapped and not allowed: #{inspect(ignored -- allowed)}
             allowed but now mapped:     #{inspect(allowed -- ignored)}

             Either map the field, or add it to the case's ignored list with a reason.
             """
    end
  end

  # A mutation may be tolerated or rejected, but it may not crash, and a rejection must
  # be the deliberate `:invalid_response` for a payload that cannot be mapped — not some
  # incidental failure. This is the half an audit can claim: a codec that stops
  # tolerating a field changes what a chunk field maps to, which the test above pins.
  test "deleting any single chunk field never raises" do
    for %{name: name, codec: codec, model: model, chunks: chunks} <- cases() do
      for {chunk, index} <- Enum.with_index(chunks), path <- paths(chunk) do
        mutated = List.replace_at(chunks, index, delete_at(chunk, path))

        case run(codec, model, mutated) do
          {:ok, _events} ->
            :ok

          {:error, %LlmCall.Error{kind: :invalid_response}} ->
            :ok

          {:error, other} ->
            flunk(
              "#{name}: deleting #{inspect(path)} from chunk #{index} must be tolerated or " <>
                "rejected as :invalid_response, got: #{inspect(other)}"
            )
        end
      end
    end
  end

  test "an unmapped provider field becomes a Raw event, not a dropped one" do
    chunk = %{
      "choices" => [
        %{
          "index" => 0,
          "delta" => %{"moderation" => %{"flagged" => true}},
          "finish_reason" => nil
        }
      ]
    }

    assert {:ok, events} = run(LlmCall.Dialect.OpenAI.Chat, "gpt-4o", [chunk])

    assert Enum.any?(events, fn
             {:message_delta, %LlmCall.StreamDelta.Raw{data: data}, nil} ->
               data == %{"data" => %{"moderation" => %{"flagged" => true}}}

             _event ->
               false
           end)
  end
end

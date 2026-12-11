defmodule LlmCall.Fixtures.GeminiInteractions do
  @moduledoc """
  Wire payloads for `LlmCall.Dialect.Gemini.Interactions`.

  The stream is one flat list of steps, so a chunk sequence names what each step
  is before it carries anything; `step.stop` closes by index only, which is why
  the codec remembers the type it opened.
  """

  def text_response do
    %{
      "interaction" => %{
        "id" => "intq_text",
        "status" => "completed",
        "steps" => [
          %{
            "type" => "thought",
            "signature" => "thought-sig",
            "summary" => [%{"type" => "text", "text" => "weighing it"}]
          },
          %{"type" => "model_output", "content" => [%{"type" => "text", "text" => "Hello there"}]}
        ],
        "usage" => %{
          "total_input_tokens" => 12,
          "total_cached_tokens" => 4,
          "total_output_tokens" => 7,
          "total_thought_tokens" => 3,
          "total_tokens" => 19
        }
      }
    }
  end

  def tool_response do
    %{
      "interaction" => %{
        "id" => "intq_tool",
        "status" => "requires_action",
        "steps" => [
          %{
            "type" => "thought",
            "signature" => "thought-sig",
            "summary" => [%{"type" => "text", "text" => "reading a.txt"}]
          },
          %{
            "type" => "function_call",
            "id" => "call_1",
            "name" => "read",
            "arguments" => %{"path" => "a.txt"}
          }
        ]
      }
    }
  end

  def error_payload do
    %{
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
  end

  def text_chunks do
    [
      %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "model_output"}},
      %{
        "event_type" => "step.delta",
        "index" => 0,
        "delta" => %{"type" => "text", "text" => "Hello"}
      },
      %{
        "event_type" => "step.delta",
        "index" => 0,
        "delta" => %{"type" => "text", "text" => " there"}
      },
      %{"event_type" => "step.stop", "index" => 0},
      completed(),
      "[DONE]"
    ]
  end

  def tool_chunks do
    [
      %{"event_type" => "step.start", "index" => 0, "step" => %{"type" => "thought"}},
      %{
        "event_type" => "step.delta",
        "index" => 0,
        "delta" => %{"type" => "thought_signature", "signature" => "thought-sig"}
      },
      %{"event_type" => "step.stop", "index" => 0},
      %{
        "event_type" => "step.start",
        "index" => 1,
        "step" => %{"type" => "function_call", "id" => "call_1", "name" => "read"}
      },
      %{
        "event_type" => "step.delta",
        "index" => 1,
        "delta" => %{"type" => "arguments_delta", "arguments" => ~s"{\"path\":\"a.txt\"}"}
      },
      %{"event_type" => "step.stop", "index" => 1},
      completed(),
      "[DONE]"
    ]
  end

  defp completed do
    %{
      "event_type" => "interaction.completed",
      "interaction" => %{
        "id" => "intq_text",
        "status" => "completed",
        "usage" => %{"total_input_tokens" => 12, "total_output_tokens" => 7, "total_tokens" => 19}
      }
    }
  end
end

defmodule LlmCall.StructsTest do
  use ExUnit.Case, async: true

  alias LlmCall.{
    Capabilities,
    Config,
    Content,
    EncodedRequest,
    Error,
    Message,
    Reasoning,
    Request,
    Response,
    ToolCall,
    ToolResult,
    ToolSpec,
    Usage
  }

  alias LlmCall.Reasoning.Capabilities, as: ReasoningCapabilities

  test "defaults match the canonical IR contract" do
    assert %Request{
             model: nil,
             system: nil,
             messages: [],
             tools: [],
             tool_choice: :auto,
             output: :text,
             reasoning: nil,
             params: %{},
             provider_options: %{},
             stream: false
           } = %Request{}

    assert %Message{role: :user, content: []} = %Message{}
    assert %ToolSpec{kind: :function, provider_options: %{}, strict: nil} = %ToolSpec{}
    assert %ToolCall{name: nil, arguments_error: nil, index: nil} = %ToolCall{}
    assert %ToolResult{content: [], is_error: false} = %ToolResult{}
    assert %Response{content: [], stop_reason: :unknown, raw: nil} = %Response{}
    assert %Usage{input_tokens: nil, cache_write_tokens: nil} = %Usage{}
    assert %Error{retryable?: false, raw: nil} = %Error{}
    assert %Capabilities{structured_output: :none, streaming: false} = %Capabilities{}
    assert %ReasoningCapabilities{summary: [], efforts: []} = %ReasoningCapabilities{}
    assert %Reasoning{effort: nil, budget_tokens: nil, provider_options: %{}} = %Reasoning{}
    assert %Config{default_provider_options: %{}, capture_raw: :none} = %Config{}
    assert %EncodedRequest{method: :post, query: %{}, headers: [], body: %{}} = %EncodedRequest{}
  end

  # The distinguishers a caller matches on: a turn that carries several kinds of part
  # has to be separable, which the struct comparison this replaced could not show.
  test "content parts are distinguishable by struct and by their own fields" do
    parts = [
      %Content.Text{text: "hi"},
      %Content.Image{source: {:base64, "AAA"}, media_type: "image/png"},
      %Content.File{source: {:url, "u"}, media_type: "application/pdf", filename: "a.pdf"},
      %Content.Thinking{text: "hmm", signature: "sig"},
      %Content.Raw{type: "audio", data: %{"id" => "a"}},
      %ToolCall{id: "call_1", name: "f"},
      %ToolResult{call_id: "call_1", content: "ok"}
    ]

    assert length(Enum.uniq_by(parts, & &1.__struct__)) == length(parts)

    response = %LlmCall.Response{content: parts}
    assert LlmCall.Response.text(response) == "hi"
    assert [%ToolCall{id: "call_1"}] = LlmCall.Response.tool_calls(response)
  end

  # The union is what `Message.t` and the codec specs reference, and the compiler
  # fills a field a union leaves out with `term()`, so a struct field that never
  # reaches the union stops being typed for every caller downstream. `ToolCall` and
  # `ToolResult` are written as bare structs in the union, which leaves all ten of
  # their fields as `term()`; they have their own `@type t` and spelling them out
  # here is a separate change, so this check covers `LlmCall.Content.*` only.
  test "the part union types every field of the LlmCall.Content.* structs it names" do
    {:ok, types} = Code.Typespec.fetch_types(LlmCall.Content)

    {:type, {:part, {:type, _, :union, branches}, _}} =
      Enum.find(types, &match?({:type, {:part, _, _}}, &1))

    untyped =
      for {:type, _, :map, fields} <- branches,
          {:type, _, :map_field_exact, [{:atom, _, :__struct__}, {:atom, _, module}]} <- fields,
          module |> Atom.to_string() |> String.starts_with?("Elixir.LlmCall.Content."),
          {:type, _, :map_field_exact, [{:atom, _, key}, {:type, _, tag, _}]} <- fields,
          key != :__struct__,
          tag == :term,
          do: {module, key}

    assert untyped == [], "Content.part() leaves these fields as term(): #{inspect(untyped)}"
  end

  test "Response.text/1 joins text parts and ignores everything else" do
    response = %Response{
      content: [
        %Content.Text{text: "Hello"},
        %ToolCall{id: "call_1", name: "f"},
        %Content.Thinking{text: "hmm"},
        %Content.Text{text: " world"}
      ]
    }

    assert Response.text(response) == "Hello world"
    assert Response.text(%Response{}) == ""
  end

  test "Response.tool_calls/1 returns only ToolCall parts in order" do
    a = %ToolCall{id: "a", name: "f"}
    b = %ToolCall{id: "b", name: "g"}
    response = %Response{content: [%Content.Text{text: "x"}, a, %ToolResult{call_id: "z"}, b]}

    assert Response.tool_calls(response) == [a, b]
  end

  test "Config.provider_options/2 merges defaults first and request wins per namespace" do
    config = %Config{
      default_provider_options: %{
        openai: %{store: true, temperature_hint: 1},
        anthropic: %{beta: "x"}
      }
    }

    request = %Request{provider_options: %{openai: %{store: false}}}

    assert Config.provider_options(request, config) == %{
             openai: %{store: false, temperature_hint: 1},
             anthropic: %{beta: "x"}
           }
  end

  test "media-related defaults" do
    assert %Request{modalities: [:text]} = %Request{}
    assert %Capabilities{modalities: [:text]} = %Capabilities{}
    assert %LlmCall.Media.Capabilities{modalities: []} = %LlmCall.Media.Capabilities{}

    video = %Content.Video{source: {:url, "https://example.com/a.mp4"}, media_type: "video/mp4"}
    assert video.media_type == "video/mp4"

    assert %Content.Video{source: {:base64, "AAA"}, media_type: nil} = %Content.Video{
             source: {:base64, "AAA"}
           }
  end

  test "Config.deep_merge/2 merges nested maps and replaces other values" do
    assert Config.deep_merge(%{"a" => %{"b" => 1, "c" => 2}}, %{"a" => %{"c" => 3}}) ==
             %{"a" => %{"b" => 1, "c" => 3}}

    assert Config.deep_merge(%{"a" => [1]}, %{"a" => [2]}) == %{"a" => [2]}
    assert Config.deep_merge(%{"a" => 1}, %{"a" => %{"b" => 2}}) == %{"a" => %{"b" => 2}}
    assert Config.deep_merge(%{}, %{"a" => 1}) == %{"a" => 1}
  end

  test "Config.deep_merge/2 rejects a non-map argument with a clear message" do
    for {canonical, native} <- [{%{}, "x"}, {%{}, [1]}, {"x", %{}}] do
      assert_raise ArgumentError, ~r/deep_merge\/2 expects two maps/, fn ->
        Config.deep_merge(canonical, native)
      end
    end
  end

  test "JSON.encode/1 and decode/1 return tagged results" do
    assert LlmCall.JSON.encode(%{"city" => "Oslo"}) == {:ok, ~s({"city":"Oslo"})}
    assert LlmCall.JSON.encode(%{}) == {:ok, "{}"}
    assert {:error, _reason} = LlmCall.JSON.encode(%{"at" => {1, 2}})

    assert LlmCall.JSON.decode(~s({"a":1})) == {:ok, %{"a" => 1}}
    assert {:error, _reason} = LlmCall.JSON.decode("{")
    assert {:error, {:not_a_binary, :not_a_string}} = LlmCall.JSON.decode(:not_a_string)
  end

  test "JSON facade accepts tagged and bang modules" do
    assert {:ok, ~s({"a":1})} = LlmCall.JSON.encode(Elixir.JSON, %{a: 1})
    assert {:ok, %{"a" => 1}} = LlmCall.JSON.decode(Elixir.JSON, ~s({"a":1}))

    assert {:ok, "MARKER:" <> _} = LlmCall.JSON.encode(LlmCall.MarkerJSON, %{a: 1})
    assert {:ok, %{"a" => 1}} = LlmCall.JSON.decode(LlmCall.MarkerJSON, ~s({"a":1}))
  end

  test "JSON facade rejects a non-atom module instead of raising" do
    assert {:error, {:missing_json_encoder, "JSON"}} = LlmCall.JSON.encode("JSON", %{})
    assert {:error, {:missing_json_decoder, "JSON"}} = LlmCall.JSON.decode("JSON", "{}")
  end
end

# Examples

Reference provider definitions. They are compiled in `:dev` and `:test` so they
cannot rot, and excluded from the Hex package.

A provider is a module you write, not a catalog entry:

```elixir
defmodule MyApp.Groq do
  use LlmCall.Provider,
    base_url: "https://api.groq.com/openai",
    auth: :bearer,
    codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
end
```

## One call

```elixir
client = LlmCall.Examples.OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

request = %LlmCall.Request{
  model: "gpt-4o",
  messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "Hi"}]}]
}

{:ok, %LlmCall.Response{} = response} = LlmCall.complete(client, request)
LlmCall.Response.text(response)
```

`codecs:` is a named map, because one endpoint can serve several request shapes:

```elixir
{:ok, %LlmCall.Media.Response{} = _media} =
  LlmCall.generate(client, %LlmCall.Media.Request{modality: :image, model: "gpt-image-1", prompt: "a cat"}, codec: :images)
```

Streaming returns a lazy `Enumerable`; a failure while reading raises
`LlmCall.HTTP.Error`, which carries the canonical error:

```elixir
{:ok, stream} = LlmCall.stream(client, %{request | stream: true})

stream
|> Stream.each(&IO.inspect(&1.type))
|> Stream.run()
```

## JSON and transport

HTTP is Finch. JSON is the `LlmCall.JSON` facade over Elixir's built-in `JSON`,
resolved at compile time from `config :llm_call, :json_library`, then per client:

```elixir
# config/config.exs
config :llm_call,
  json_library: Jason,
  http_opts: [name: MyApp.Finch],
  timeout: 30_000
```

```elixir
# per provider
defmodule MyApp.Groq do
  use LlmCall.Provider,
    base_url: "https://api.groq.com/openai",
    auth: :bearer,
    json_library: Jason,
    codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
end

# or per client
MyApp.Groq.client(api_key: System.fetch_env!("GROQ_API_KEY"), json_library: Jason)
```

The JSON module is written into the client's `%LlmCall.Config{}`, so the codecs
decode tool-call arguments with the same implementation as the transport.

## Tools

The library derives and projects the schema for its codec; running a tool stays
yours. Name a [`tool_call`](https://hex.pm/packages/tool_call) module in
`request.tools` and the root [README's Tools section](../README.md#tools) covers
the full contract:

```elixir
defmodule MyApp.Tools.Weather do
  use ToolCall

  @doc """
  Get the forecast for a city.

  ## Parameters
    * `city` - city name
  """
  @spec get_weather(city :: String.t()) :: {:ok, %{temp: float()}}
  def get_weather(city), do: {:ok, %{temp: 21.5}}
end

request = %{request | tools: [MyApp.Tools.Weather]}
{:ok, response} = LlmCall.complete(client, request)

for call <- LlmCall.Response.tool_calls(response) do
  {:ok, result} = ToolCall.run(MyApp.Tools.Weather, call.name, call.arguments)
  # build the %LlmCall.ToolResult{} and send the next request yourself
end
```

## Hosted tools

A provider-hosted tool (web search, grounding, server tools) is a builtin tool
whose `name` is the vendor's own identifier:

```elixir
%LlmCall.ToolSpec{kind: :builtin, name: "web_search_20250305", provider_options: %{"max_uses" => 5}}
```

The codec forwards it verbatim when it declares `builtin_tools: :passthrough`;
otherwise it is a validation error. Results stay in `%LlmCall.Content.Raw{}` until
a second codec needs a shared shape for them.

## HTTP/2

DeepSeek answers over HTTP/2. Nothing in the library chooses a protocol — Finch
does, from the pool's `:protocols` — so this is configuration, not code:

```elixir
# config/runtime.exs
config :llm_call,
  pools: %{
    "https://api.deepseek.com" => [count: 1, protocols: [:http2]],
    default: [size: 50]
  }
```

```elixir
client = LlmCall.Examples.DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY"))

request = %LlmCall.Request{
  model: "deepseek-chat",
  messages: [%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: "Hi"}]}]
}

{:ok, response} = LlmCall.complete(client, request)
LlmCall.Response.text(response)
```

A pool of one HTTP/2 connection carries many concurrent calls; a pool of one
HTTP/1 connection serialises them. `protocols: [:http2]` has no ALPN fallback, so
an HTTP/1 endpoint fails as a transport error — `[:http1, :http2]` negotiates but
does not multiplex, per Finch's own documentation.

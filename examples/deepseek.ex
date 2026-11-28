defmodule LlmCall.Examples.DeepSeek do
  @moduledoc """
  An OpenAI-compatible provider: the OpenAI Chat codec, another base URL.

  This is the escape hatch the design describes — a compatible API reuses the
  codec and changes the endpoint, auth shape and `provider_options` namespace.

  Hosted tools (for example DeepSeek's web search) go through the builtin tool
  envelope when the codec forwards them:

      tools = [%LlmCall.ToolSpec{kind: :builtin, name: "web_search"}]

  ## HTTP/2

  DeepSeek answers over HTTP/2, and this is where the pool's protocol matters:
  an HTTP/1 pool holds one connection per in-flight request, so its `size` is a
  hard concurrency ceiling. An HTTP/2 pool multiplexes — `count: 1` carries up to
  the server's `max_concurrent_streams` at once.

  Configure it per origin, in `config/runtime.exs`:

      config :llm_call,
        pools: %{
          "https://api.deepseek.com" => [count: 1, protocols: [:http2]],
          default: [size: 50]
        }

  `protocols: [:http2]` is HTTP/2 **only** — there is no ALPN fallback, so pointing
  it at an HTTP/1 server fails as a transport error rather than degrading. Use
  `[:http1, :http2]` when the endpoint may only speak HTTP/1, and note that Finch
  documents such a pool as *not* multiplexing: it is a compatibility setting, not
  an HTTP/2 one.

  A string key must match the request origin — scheme, host and port. `:default` is
  optional: an origin with no entry falls back to it, and with no `:default` at all
  Finch's own default applies, which is `size: 50`, `count: 1`, `protocols:
  [:http1]`.
  """

  use LlmCall.Provider,
    base_url: "https://api.deepseek.com",
    auth: :bearer,
    codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
end

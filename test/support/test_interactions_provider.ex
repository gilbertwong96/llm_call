defmodule LlmCall.TestInteractionsProvider do
  @moduledoc """
  Provider definition for the client-level tests of the interactions codec.

  `auth: :none` because the endpoint's token is the caller's and none of these tests
  reach a real host; `http_opts` names the HTTP/1 pool for the same reason
  `LlmCall.TestProvider` does.
  """

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: :none,
    codecs: [chat: LlmCall.Dialect.Gemini.Interactions],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

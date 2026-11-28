defmodule LlmCall.TestProvider do
  @moduledoc """
  Provider definition used by the client tests.

  `http_opts: [name: LlmCall.TestProvider.Finch]` is declared here, not left to the
  default, because the default pool is HTTP/2 and every test server in this suite speaks
  HTTP/1 over plaintext. `LlmCall.Provider.build/2` refuses that combination, and this is
  the fix it asks for: name an HTTP/1 pool. `test_helper.exs` starts it.
  """

  use LlmCall.Provider,
    base_url: "https://api.example.test/v1",
    auth: :bearer,
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

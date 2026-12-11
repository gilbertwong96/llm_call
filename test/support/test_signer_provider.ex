defmodule LlmCall.TestSignerProvider do
  @moduledoc "A provider whose auth is a declared signer, with the test codec."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestSigner, marker: "declared"},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.TestRewritingSignerProvider do
  @moduledoc "A provider whose signer replaces the request body."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestRewritingSigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.TestRaisingSignerProvider do
  @moduledoc "A provider whose signer raises."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestRaisingSigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.TestMalformedSignerProvider do
  @moduledoc "A provider whose signer returns neither a request nor an error."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestMalformedSigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.TestThrowingSignerProvider do
  @moduledoc "A provider whose signer throws."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestThrowingSigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

defmodule LlmCall.TestExitingSignerProvider do
  @moduledoc "A provider whose signer exits."

  use LlmCall.Provider,
    base_url: "https://api.example.test",
    auth: {:signer, LlmCall.TestExitingSigner, []},
    codecs: [chat: LlmCall.TestCodec.Fake],
    http_opts: [name: LlmCall.TestProvider.Finch]
end

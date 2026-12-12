defmodule LlmCall.Examples.GeminiInteractions do
  @moduledoc """
  Gemini's `interactions` endpoint, declared on its own because it does not share the
  host's auth shape.

  The plan models (`gemini-4-hydrogen` and siblings) take an OAuth access token, while
  `generateContent` and Imagen's `predict` take an API key in `x-goog-api-key`. One
  declaration cannot carry both: `api_key:` adds the declared header and nothing replaces
  it, so a provider serving all three sends the token as an API key and the endpoint
  answers 401 with nothing naming the mistake. `LlmCall.Examples.Gemini` is that
  host-level declaration, and this codec is the one it gets wrong.

  `auth: :bearer` sends exactly one header — `authorization: Bearer <token>` — from
  `client(api_key: token)`. A caller that has to assemble the header itself declares
  `auth: :none` with `headers: [{"authorization", "Bearer " <> token}]` instead.
  """

  use LlmCall.Provider,
    base_url: "https://generativelanguage.googleapis.com",
    auth: :bearer,
    codecs: [chat: LlmCall.Dialect.Gemini.Interactions],
    timeout: 120_000
end

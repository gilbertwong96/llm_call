defmodule LlmCall.Examples.Gemini do
  @moduledoc """
  Gemini's endpoint: the API key travels in a header, and every codec lives under
  `v1beta` with a different path.

  `GenerateContent` can return text and images from one request through
  `Request.modalities`; Imagen's `predict` is a separate media codec. The plan models
  (`gemini-4-hydrogen` and siblings) are not served by either — they answer on the
  `interactions` endpoint, declared here as a third codec key.

  The declaration's `auth:` fits the two key-based codecs. The `interactions` endpoint
  takes an OAuth access token, which this declaration would send as `x-goog-api-key`
  as well: `api_key:` adds that header, it does not replace it.
  `LlmCall.Examples.GeminiInteractions` is the second provider that shape needs, and
  `client(api_key: token)` there sends exactly one header. This example keeps one
  declaration for the whole host rather than two, so its `auth:` is the wrong shape for
  the third codec — `ultra:` is here to show a host-level declaration, not to be called
  through.
  """

  use LlmCall.Provider,
    base_url: "https://generativelanguage.googleapis.com",
    auth: {:header, "x-goog-api-key"},
    codecs: [
      chat: LlmCall.Dialect.Gemini.GenerateContent,
      images: LlmCall.Media.Dialect.Gemini.Predict,
      ultra: LlmCall.Dialect.Gemini.Interactions
    ],
    timeout: 120_000
end

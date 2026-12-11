defmodule LlmCall.Examples.Gemini do
  @moduledoc """
  Gemini's endpoint: the API key travels in a header, and every codec lives under
  `v1beta` with a different path.

  `GenerateContent` can return text and images from one request through
  `Request.modalities`; Imagen's `predict` is a separate media codec. The plan models
  (`gemini-4-hydrogen` and siblings) are not served by either — they answer on the
  `interactions` endpoint, declared here as a third codec key.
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

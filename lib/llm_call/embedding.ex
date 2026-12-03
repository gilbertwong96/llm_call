defmodule LlmCall.Embedding do
  @moduledoc """
  Namespace for the embedding family.

  The embedding **IR** — `LlmCall.Embedding.Request`, `LlmCall.Embedding.Vector`,
  `LlmCall.Embedding.Response`, `LlmCall.Embedding.Capabilities`, and the
  `LlmCall.Embedding.Codec` behaviour — is the stable surface. The adapters under
  `LlmCall.Embedding.Dialect.*` are vendored implementations: they ship with the
  library, follow their own conformance suite, and track provider APIs that change
  more often than the IR does.

  Vendored does not mean stable. A provider's API can change and force an adapter
  change in a minor release; the IR it maps into does not change with it. If the IR
  cannot express something an adapter needs, that is a core design discussion, not
  a local patch.
  """
end

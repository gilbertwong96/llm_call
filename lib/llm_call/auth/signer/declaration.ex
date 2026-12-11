defmodule LlmCall.Auth.Signer.Declaration do
  @moduledoc """
  What a provider declares as its signer: the module that signs, and the options it was
  declared with.

  It is a struct rather than a bare map because the two fields have different exposure.
  `opts` is where a signing key lives — a DPoP private key, a shared secret — so it is
  left out of `Inspect`. `module` is the first thing a bug report needs, so it is not. A
  plain map cannot say that, and hiding the whole field would leave a caller asking which
  signer ran with no way to answer from a log line.
  """

  @derive {Inspect, except: [:opts]}

  defstruct [:module, opts: []]

  @type t :: %__MODULE__{module: module(), opts: keyword()}
end

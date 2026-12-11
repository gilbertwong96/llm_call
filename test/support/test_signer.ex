defmodule LlmCall.TestSigner do
  @moduledoc """
  A signer that stamps what it was handed onto the request.

  It exists to prove the seam rather than a signature: the body hash differs for
  different bodies, which is the only evidence that the signer sees the bytes that go
  on the wire, and the other headers say whether the declaration's options and the
  transport's `query` and `credentials` arrived.

  A lane with no body — a media poll or a fetch — hands over `nil`, which the contract
  says a signer has to treat as empty bytes.
  """

  @behaviour LlmCall.Auth.Signer

  @impl true
  def sign(%LlmCall.HTTP.Request{} = request, opts) do
    hash =
      :crypto.hash(:sha256, IO.iodata_to_binary(request.body || ""))
      |> Base.encode16(case: :lower)

    headers =
      [
        {"x-body-hash", hash},
        {"x-signer-marker", to_string(opts[:marker])},
        {"x-signer-query", Integer.to_string(map_size(opts[:query] || %{}))},
        {"x-signer-credentials", if(opts[:credentials], do: "present", else: "absent")}
      ] ++ request.headers

    {:ok, %{request | headers: headers}}
  end
end

defmodule LlmCall.TestRewritingSigner do
  @moduledoc """
  A signer that replaces the body it was given.

  It proves the transport sends what the signer returned rather than the request it
  built.
  """

  @behaviour LlmCall.Auth.Signer

  @impl true
  def sign(%LlmCall.HTTP.Request{} = request, _opts) do
    {:ok, %{request | body: ~s({"rewritten":true})}}
  end
end

defmodule LlmCall.TestRaisingSigner do
  @moduledoc """
  A signer that raises.

  A signer is caller-supplied code, so a bug in one has to fail the call rather than
  escape as an exception.
  """

  @behaviour LlmCall.Auth.Signer

  @impl true
  def sign(%LlmCall.HTTP.Request{}, _opts), do: raise("signer bug")
end

defmodule LlmCall.TestMalformedSigner do
  @moduledoc """
  A signer that returns something neither a request nor an error.

  Deliberately not `@behaviour LlmCall.Auth.Signer`: it exists to violate that contract,
  so declaring it would make Dialyzer report the violation in a module whose whole job is
  to have one.
  """

  def sign(%LlmCall.HTTP.Request{}, _opts), do: :nope
end

defmodule LlmCall.TestThrowingSigner do
  @moduledoc """
  A signer that throws.

  `rescue` does not catch a throw, so a signer that uses one for control flow would
  otherwise escape the call entirely.
  """

  @behaviour LlmCall.Auth.Signer

  @impl true
  def sign(%LlmCall.HTTP.Request{}, _opts), do: throw(:signer_bug)
end

defmodule LlmCall.TestExitingSigner do
  @moduledoc """
  A signer that exits.

  An exit is the third way BEAM code fails, and it is not an exception either.
  """

  @behaviour LlmCall.Auth.Signer

  @impl true
  def sign(%LlmCall.HTTP.Request{}, _opts), do: exit(:signer_bug)
end

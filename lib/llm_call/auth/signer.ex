defmodule LlmCall.Auth.Signer do
  @moduledoc """
  A module that signs one outbound request.

  A signer exists because some auth is a property of the request, not of the client.
  A DPoP proof binds the method, the URL and a hash of the body; a SigV4 signature
  binds those plus a timestamp, a region and a service. None of that can be a header
  a caller sets in advance, which is why signing sits beside the transport and runs
  after the body has been serialized.

  Declared as `auth: {:signer, module, opts}` on a provider. The transport calls
  `sign/2` once per request with the request it is about to send, and sends whatever
  comes back:

      def sign(%LlmCall.HTTP.Request{} = request, opts) do
        {:ok, %{request | headers: [{"dpop", proof(request, opts)} | request.headers]}}
      end

  `opts` is the declaration's keyword list, merged with the inputs the transport owns:
  `:query`, because the query travels separately from `url`, and `:credentials` when the
  client carries any. Those two win over a declaration that tried to set them.

  What a signer must not do:

    * cache. `credentials:` may be a 0-arity function, called once per request so a
      short-lived secret is fresh; a cached signature is a stale one, and a cached
      secret outlives its expiry.
    * read the request body from anywhere else. The bytes handed to it are the bytes
      that go on the wire — signing a re-encoding of the canonical request would bind
      different bytes than the ones sent.
    * decide policy. A signer adds or rewrites headers and returns; retrying a
      `401` that carried a nonce is the caller's loop, because this library never
      retries.
  """

  @doc """
  Signs one outbound request.

  Returns the request to send, which need not be the one it was given, or a typed
  error. Raising is caught by the transport and reported as a validation error naming
  the module, so a signer with a bug fails one call rather than the process.
  """
  @callback sign(LlmCall.HTTP.Request.t(), keyword()) ::
              {:ok, LlmCall.HTTP.Request.t()} | {:error, LlmCall.Error.t()}
end

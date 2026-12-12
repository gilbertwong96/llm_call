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
  `:credentials` when the client carries any, and `:query` — the query map as the caller
  and the codec wrote it. `request.url` already carries the query, encoded for the wire,
  so a signer that has to canonicalise it reads `:query` instead of parsing the URL: the
  two encodings differ, and SigV4's canonical form sorts after encoding and writes a space
  as `%20` where the URL has `+`. A declaration that tries to set either is refused when
  the provider compiles, so the transport's values are the only ones that reach a signer.

  `body` is `nil` on a lane that has none — a media poll or a fetch — so a signer that
  hashes it has to treat `nil` as empty bytes.

  ### The stream signs once

  `LlmCall.stream/3` signs the request when the stream is built, not on every
  reduction: reducing the same stream twice re-sends the same signed request. For a
  signature that is fine — SigV4's window is minutes — but a single-use proof is spent
  on the first attempt. A caller that needs a fresh proof per attempt builds a fresh
  stream. This library never retries, so it cannot mint one for you.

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
  error. A return that is neither is reported as a validation error naming the module,
  so a malformed return fails one call rather than the process — and so does raising,
  throwing or exiting, which are the three ways BEAM code fails and none of which a
  caller can catch from a library that returns errors.
  """
  @callback sign(LlmCall.HTTP.Request.t(), keyword()) ::
              {:ok, LlmCall.HTTP.Request.t()} | {:error, LlmCall.Error.t()}
end

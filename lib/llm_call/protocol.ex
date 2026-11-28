defmodule LlmCall.Protocol do
  @moduledoc """
  Corrects an origin's pool when its host turns out not to speak HTTP/2.

  The default pool is HTTP/2 — the providers this library targets answer over it, and it
  is the only protocol where one connection multiplexes. A host that only speaks HTTP/1
  cannot be served by that pool: Finch fails the request with
  `reason: :pool_not_available`, and it fails **every** request, each after waiting the
  pool's `:pool_timeout`. That is too expensive to repeat, so the correction is made once
  and remembered.

  ## Why this is not a retry

  Nothing here re-sends a request. `downgrade/2` registers an HTTP/1 pool for one origin
  and returns; the caller decides whether to attempt the request again, and the second
  attempt resolves to the corrected pool through Finch's own per-origin lookup. A
  library-side retry would be a policy decision this library does not make (see
  `LlmCall.Error` on `retryable?`).

  ## What to do with the first failure

  The request that discovered the mismatch still failed, and it is
  `reason: :pool_not_available`, `retryable?: true`. The shape a caller wants:

      case LlmCall.complete(client, request) do
        {:error, %LlmCall.Error{reason: :pool_not_available} = error} ->
          origin = LlmCall.Client.origin(client)
          :ok = LlmCall.Protocol.downgrade(client.http_opts[:name], origin)
          # retry once; the pool now answers

        other ->
          other
      end

  A plaintext `base_url` never needs this: `LlmCall.Application.pool_name_for/1` gives
  `http://` an HTTP/1 pool in the first place, because Mint's HTTP/2 over `http://` assumes
  prior knowledge and would send h2 frames to a server speaking HTTP/1 text.
  """

  alias LlmCall.HTTP

  @doc """
  Registers an HTTP/1 pool for `origin` under the Finch instance `pool`.

  `origin` is a URL or a `scheme://host[:port]` string; Finch resolves the request origin
  from the URL it is about to call, so the pool key has to match that exactly. Returns
  `:ok` when the pool is registered (including when it already was), or
  `{:error, {:unknown_pool, name}}` when the Finch instance is not running.

  Options are `LlmCall.Application.h1_pool_opts/0` unless overridden, so a corrected origin
  gets a real HTTP/1 ceiling rather than inheriting the HTTP/2 settings, where `size` is
  ignored.
  """
  @spec downgrade(atom(), String.t() | URI.t(), keyword()) ::
          :ok | {:error, {:unknown_pool, atom()}}
  def downgrade(pool, origin, opts \\ [])

  def downgrade(pool, origin, opts) when is_atom(pool) do
    with :ok <- ensure_running(pool) do
      pool_opts = Keyword.merge(LlmCall.Application.h1_pool_opts(), opts)
      Finch.start_pool(pool, Finch.Pool.new(origin_uri(origin)), pool_opts)
    end
  end

  defp ensure_running(pool) do
    if HTTP.pool_alive?(pool), do: :ok, else: {:error, {:unknown_pool, pool}}
  end

  # Finch canonicalizes the key itself; passing the URL through is enough, and a URL with a
  # path is accepted since the path plays no part in pool identity.
  defp origin_uri(origin) when is_binary(origin), do: origin
  defp origin_uri(%URI{} = uri), do: URI.to_string(uri)
end

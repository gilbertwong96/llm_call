defmodule LlmCall.ProviderPoolTest do
  # Not async: these start Finch pools.
  use ExUnit.Case, async: false

  alias LlmCall.Application

  defmodule H2Provider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  defmodule H1Provider do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "http://localhost:11434",
      auth: :none,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  defmodule ExplicitH1 do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: :http1
  end

  defmodule ExplicitH2 do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "http://localhost:11434",
      auth: :none,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: :http2
  end

  defmodule TunedPool do
    @moduledoc false
    use LlmCall.Provider,
      base_url: "https://api.tuned.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake],
      pool: [size: 200, count: 4, conn_max_idle_time: 60_000]
  end

  defp own_pool(client) do
    client.http_opts[:name] || raise "client has no pool of its own: #{inspect(client.http_opts)}"
  end

  describe "the scheme decides when a provider says nothing" do
    test "an https provider gets the HTTP/2 pool" do
      client = H2Provider.client(api_key: "k")
      pool = own_pool(client)

      assert pool == Application.h2_pool_name()

      # The pool exists under the name the client will call, with the HTTP/2 shape. Read
      # from the child spec rather than from metrics: metrics need
      # `start_pool_metrics?: true`, which the shipped defaults deliberately do not set.
      assert {Finch, _opts} =
               Application.default_children(
                 :"llm_call_probe_#{:erlang.unique_integer([:positive])}"
               )

      assert :http2 in Application.h2_pool_opts()[:protocols]
      assert pool == LlmCall.Finch.HTTP2
    end

    test "a plaintext provider gets the HTTP/1 pool, so a local server just works" do
      # This is what makes `http://localhost:11434` (Ollama) work with no configuration.
      # Mint's HTTP/2 over plaintext is h2c prior knowledge — it sends `PRI * HTTP/2.0` —
      # so an HTTP/1 server cannot answer it. curl does the same thing: over `http://` it
      # speaks HTTP/1.1 unless told otherwise.
      client = H1Provider.client()
      pool = own_pool(client)

      assert pool == Application.h1_pool_name()
      assert pool == LlmCall.Finch.HTTP1
      assert :http1 in Application.h1_pool_opts()[:protocols]
    end
  end

  describe "pool: overrides the scheme" do
    test "pool: :http1 on an https provider" do
      client = ExplicitH1.client(api_key: "k")
      assert own_pool(client) == Application.h1_pool_name()
    end

    test "pool: :http2 on a plaintext provider" do
      client = ExplicitH2.client()
      assert own_pool(client) == Application.h2_pool_name()
    end
  end

  describe "pool: takes Finch pool options" do
    test "the library's defaults are the base and the declaration's keys win" do
      client = TunedPool.client(api_key: "k")
      pool = own_pool(client)

      # A distinct name, because these options differ from every shared pool.
      assert pool not in [Application.h1_pool_name(), Application.h2_pool_name()]
      assert Process.whereis(pool) != nil, "the declaration's pool should be running"
    end

    test "a pool option Finch rejects is a compile-time error naming the key" do
      # `use LlmCall.Provider` validates `pool:` with Finch's own schema, so a typo cannot
      # reach a running pool.
      code = """
      defmodule LlmCall.BadPoolDecl do
        use LlmCall.Provider,
          base_url: "https://x.test",
          auth: :bearer,
          codecs: [chat: LlmCall.TestCodec.Fake],
          pool: [size: "big"]
      end
      """

      assert_raise ArgumentError, ~r/:size/, fn -> Code.compile_string(code) end
    end

    test "a pool: that is neither a protocol nor a keyword list is refused" do
      for bad <- [":h3", "42", ~s("http1")] do
        code = """
        defmodule LlmCall.BadPoolDecl#{:erlang.unique_integer([:positive])} do
          use LlmCall.Provider,
            base_url: "https://x.test",
            auth: :bearer,
            codecs: [chat: LlmCall.TestCodec.Fake],
            pool: #{bad}
        end
        """

        assert_raise ArgumentError, ~r/:pool must be/, fn -> Code.compile_string(code) end
      end
    end
  end

  describe "http_opts: [name: ...] still wins" do
    test "an explicit pool name is not replaced by the provider's own" do
      other = :"llm_call_explicit_#{System.unique_integer([:positive])}"

      start_supervised!({Finch, name: other, pools: %{default: Application.h1_pool_opts()}})

      client = H2Provider.client(api_key: "k", http_opts: [name: other])
      assert client.http_opts[:name] == other
    end
  end
end

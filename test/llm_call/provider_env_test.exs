defmodule LlmCall.ProviderEnvTest do
  use ExUnit.Case, async: false

  alias LlmCall.Client

  defmodule DeclaringProvider do
    @moduledoc false

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :none,
      http_opts: [pool_timeout: 1],
      timeout: 5_000,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:llm_call, :http_opts)
      Application.delete_env(:llm_call, :timeout)
    end)

    :ok
  end

  defmodule NoPoolProvider do
    @moduledoc "A provider that declares no pool, so the configured default applies."

    use LlmCall.Provider,
      base_url: "https://api.example.test",
      auth: :bearer,
      codecs: [chat: LlmCall.TestCodec.Fake]
  end

  test "config :llm_call, :http_opts applies when the provider declares none" do
    Application.put_env(:llm_call, :http_opts, pool_timeout: 999)

    # `TestProvider` declares its own pool, so a provider with no `http_opts` is needed to
    # observe the application-wide default winning.
    client = NoPoolProvider.client(api_key: "k")
    assert client.http_opts[:pool_timeout] == 999
  end

  test "a provider declaration wins over config :llm_call, :http_opts" do
    Application.put_env(:llm_call, :http_opts, pool_timeout: 999)

    # Every client now carries a `:name` — the pool its provider is served by — so the
    # declaration's values are asserted on the keys it set.
    client = DeclaringProvider.client([])
    assert client.http_opts[:pool_timeout] == 1
    assert client.http_opts[:name] == LlmCall.Application.h2_pool_name()
  end

  test "config :llm_call, :timeout applies when the provider declares none" do
    Application.put_env(:llm_call, :timeout, 12_345)

    assert %Client{timeout: 12_345} = LlmCall.TestProvider.client(api_key: "k")
  end

  test "a provider declaration wins over config :llm_call, :timeout" do
    Application.put_env(:llm_call, :timeout, 12_345)

    assert %Client{timeout: 5_000} = DeclaringProvider.client([])
  end

  test "the built-in defaults apply when nothing is configured" do
    client = NoPoolProvider.client(api_key: "k")
    # `NoPoolProvider` is `https://`, so the scheme gives it the HTTP/2 pool.
    assert client.http_opts[:name] == LlmCall.Application.h2_pool_name()
    assert client.timeout == 60_000
  end
end

# The default pool is HTTP/2; every test server here speaks HTTP/1 over plaintext, which
# `LlmCall.Provider.build/2` refuses. One shared HTTP/1 pool is what the test providers name.
{:ok, _} =
  Finch.start_link(
    name: LlmCall.TestProvider.Finch,
    pools: %{default: LlmCall.Application.h1_pool_opts()}
  )

ExUnit.start()

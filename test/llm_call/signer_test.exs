defmodule LlmCall.SignerTest do
  use ExUnit.Case, async: true

  test "SigV4 declares the signer behaviour" do
    behaviours =
      LlmCall.Auth.SigV4.__info__(:attributes)
      |> Keyword.get_values(:behaviour)
      |> List.flatten()

    assert LlmCall.Auth.Signer in behaviours
  end
end

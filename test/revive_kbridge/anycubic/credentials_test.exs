defmodule ReviveKbridge.Anycubic.CredentialsTest do
  use ExUnit.Case, async: true

  alias ReviveKbridge.Anycubic.Credentials

  test "generates expected double-MD5 signature" do
    token = "0123456789abcdefABCDEF0123456789"
    ts = 1_700_000_000_000
    nonce = "AbCd12"

    first = :crypto.hash(:md5, "0123456789abcdef") |> Base.encode16(case: :lower)
    expected = :crypto.hash(:md5, first <> "1700000000000AbCd12") |> Base.encode16(case: :lower)

    assert Credentials.generate_signature(token, ts, nonce) == expected
  end

  test "decrypts AES-128-CBC PKCS7-padded info blob" do
    key = "ABCDEF0123456789"
    iv = "1234567890abcdef"
    json = Jason.encode!(%{"username" => "user42", "password" => "secret", "deviceId" => "abc123", "modeId" => 20030})
    pad = 16 - rem(byte_size(json), 16)
    padded = json <> :binary.copy(<<pad>>, pad)
    enc = :crypto.crypto_one_time(:aes_128_cbc, key, iv, padded, true) |> Base.encode64()

    assert {:ok, decoded} = Credentials.decrypt_info(enc, key, iv)
    assert decoded["username"] == "user42"
    assert decoded["modeId"] == 20030
  end
end

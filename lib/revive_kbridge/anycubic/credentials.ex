defmodule ReviveKbridge.Anycubic.Credentials do
  @moduledoc """
  Fetches and decrypts Anycubic Kobra local LAN MQTT credentials via HTTP
  `/info` + `/ctrl` on port 18910.
  """

  @alnum ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

  @doc """
  Generates the MD5 challenge signature expected by `/ctrl`.
  """
  def generate_signature(token, ts, nonce)
      when is_binary(token) and byte_size(token) >= 16 and is_integer(ts) and is_binary(nonce) do
    first =
      :crypto.hash(:md5, binary_part(token, 0, 16))
      |> Base.encode16(case: :lower)

    :crypto.hash(:md5, first <> Integer.to_string(ts) <> nonce)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Decrypts the base64 AES-128-CBC payload returned by `/ctrl`.
  """
  def decrypt_info(encrypted_b64, key, iv)
      when is_binary(encrypted_b64) and is_binary(key) and is_binary(iv) do
    with {:ok, raw} <- Base.decode64(encrypted_b64),
         padded when is_binary(padded) <-
           :crypto.crypto_one_time(:aes_128_cbc, key, iv, raw, false),
         {:ok, plaintext} <- pkcs7_unpad(padded, 16),
         {:ok, decoded} <- Jason.decode(plaintext) do
      {:ok, decoded}
    else
      :error -> {:error, :invalid_base64}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pkcs7_unpad(<<>>, _block_size), do: {:error, :empty_plaintext}

  defp pkcs7_unpad(data, block_size) do
    len = byte_size(data)
    pad = :binary.last(data)

    if pad >= 1 and pad <= block_size and pad <= len do
      prefix_len = len - pad
      <<prefix::binary-size(prefix_len), padding::binary-size(pad)>> = data
      expected = :binary.copy(<<pad>>, pad)

      if padding == expected do
        {:ok, prefix}
      else
        {:error, :invalid_padding}
      end
    else
      {:error, :invalid_padding}
    end
  end

  @doc """
  Connects to `http://<ip>:<port>/info` and `/ctrl` to recover MQTT credentials.
  """
  def fetch(ip, port \\ 18910) when is_binary(ip) do
    nonce = random_nonce(6)
    base_url = "http://#{ip}:#{port}"

    with {:ok, %{status: 200, body: info}} when is_map(info) <-
           Req.get("#{base_url}/info", receive_timeout: 10_000, connect_options: [timeout: 5_000]),
         token when is_binary(token) and byte_size(token) >= 32 <- info["token"],
         ts = System.system_time(:millisecond),
         sign = generate_signature(token, ts, nonce),
         {:ok, %{status: 200, body: ctrl}} when is_map(ctrl) <-
           Req.post("#{base_url}/ctrl",
             params: [ts: ts, nonce: nonce, sign: sign, did: "random"],
             receive_timeout: 10_000,
             connect_options: [timeout: 5_000]
           ),
         %{"data" => %{"info" => enc, "token" => iv}} <- ctrl,
         key = binary_part(token, 16, 16),
         {:ok, result} <- decrypt_info(enc, key, iv) do
      if Map.has_key?(result, "error") do
        {:error, result["error"]}
      else
        {:ok,
         %{
           ip: result["ip"] || ip,
           username: result["username"] || "",
           password: result["password"] || "",
           device_id: result["deviceId"] || "",
           mode_id: to_string(result["modeId"] || "20030"),
           model: result["modelName"] || "Anycubic Kobra X"
         }}
      end
    else
      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_response, other}}
    end
  end

  defp random_nonce(len) do
    for _ <- 1..len, into: "" do
      <<Enum.random(@alnum)>>
    end
  end
end

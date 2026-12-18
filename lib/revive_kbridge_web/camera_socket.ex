defmodule ReviveKbridgeWeb.CameraSocket do
  @moduledoc """
  WebSocket handler streaming pure-Elixir fMP4 segments (init + keyframe-aligned
  moof/mdat media segments) to the `MseCamera` LiveView JS hook.
  """

  @behaviour WebSock

  alias ReviveKbridge.Printer.Camera

  @impl true
  def init(%{printer_id: printer_id}) do
    state = %{printer_id: printer_id, init_sent: false, got_keyframe: false}

    case Camera.subscribe_fmp4(printer_id) do
      :ok ->
        {:ok, state}

      _ ->
        msg = Jason.encode!(%{"type" => "unsupported"})
        {:push, [{:text, msg}], state}
    end
  end

  @impl true
  def handle_in(_frame, state), do: {:ok, state}

  @impl true
  def handle_info({:fmp4_init, pid, codec, init_seg}, %{printer_id: pid} = state) do
    meta = Jason.encode!(%{"type" => "init", "codec" => codec})

    {:push, [{:text, meta}, {:binary, init_seg}],
     %{state | init_sent: true, got_keyframe: false}}
  end

  def handle_info({:fmp4_media, pid, seg, key?}, %{printer_id: pid, init_sent: true} = state) do
    if state.got_keyframe or key? do
      {:push, [{:binary, seg}], %{state | got_keyframe: true}}
    else
      {:ok, state}
    end
  end

  def handle_info({:fmp4_unsupported, pid}, %{printer_id: pid} = state) do
    {:push, [{:text, Jason.encode!(%{"type" => "unsupported"})}], state}
  end

  def handle_info({:fmp4_error, pid, message}, %{printer_id: pid} = state) do
    {:push, [{:text, Jason.encode!(%{"type" => "error", "message" => message})}], state}
  end

  def handle_info({:fmp4_status, pid, message}, %{printer_id: pid} = state) do
    {:push, [{:text, Jason.encode!(%{"type" => "status", "message" => message})}], state}
  end

  def handle_info({:fmp4_stopped, pid}, %{printer_id: pid} = state) do
    {:push, [{:text, Jason.encode!(%{"type" => "stopped"})}], %{state | init_sent: false, got_keyframe: false}}
  end

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, %{printer_id: pid}) do
    Camera.unsubscribe_fmp4(pid)
    :ok
  end
end

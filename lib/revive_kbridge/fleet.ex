defmodule ReviveKbridge.Fleet do
  @moduledoc """
  Dynamic multi-printer orchestrator. Starts, stops, pairs, updates, and
  removes per-printer supervision subtrees with zero server restarts.
  """

  require Logger
  alias ReviveKbridge.Anycubic.{Credentials, Uploader}
  alias ReviveKbridge.Printer.{MqttClient, State}
  alias ReviveKbridge.Printer.Supervisor, as: PrinterSupervisor
  alias ReviveKbridge.Printers
  alias ReviveKbridge.Printers.Printer

  def start_all_enabled do
    Printers.list_enabled_printers()
    |> Enum.each(&start_printer/1)
  end

  def start_printer(%Printer{enabled: false}), do: {:ok, :disabled}

  def start_printer(%Printer{} = printer) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:sup, printer.id}) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        DynamicSupervisor.start_child(ReviveKbridge.Fleet.Supervisor, {PrinterSupervisor, printer})
    end
  end

  def stop_printer(printer_id) do
    case Registry.lookup(ReviveKbridge.PrinterRegistry, {:sup, printer_id}) do
      [{pid, _}] ->
        DynamicSupervisor.terminate_child(ReviveKbridge.Fleet.Supervisor, pid)

      [] ->
        :ok
    end
  end

  def restart_printer(%Printer{} = printer) do
    _ = stop_printer(printer.id)
    if printer.enabled, do: start_printer(printer), else: {:ok, :disabled}
  end

  def list_states do
    Printers.list_printers()
    |> Enum.map(fn printer ->
      State.get(printer.id) || offline_snapshot(printer)
    end)
  end

  def get_state(printer_id) do
    case State.get(printer_id) do
      nil ->
        case Printers.get_printer(printer_id) do
          nil -> nil
          printer -> offline_snapshot(printer)
        end

      state ->
        state
    end
  end

  @doc """
  Fetches MQTT credentials from a printer on the LAN (`http://<ip>:18910`),
  persists it in SQLite, and starts its live supervision subtree immediately.
  """
  def pair_and_add_printer(ip, opts \\ %{}) when is_binary(ip) do
    trimmed_ip = ip |> String.trim() |> String.split(":") |> hd()

    with {:ok, creds} <- Credentials.fetch(trimmed_ip) do
      name =
        case Map.get(opts, "name") || Map.get(opts, :name) do
          n when is_binary(n) and n != "" -> n
          _ -> creds.model || "Anycubic Kobra X"
        end

      port =
        case Map.get(opts, "moonraker_port") || Map.get(opts, :moonraker_port) do
          p when is_integer(p) and p > 0 -> p
          p when is_binary(p) and p != "" -> String.to_integer(p)
          _ -> Printers.next_available_moonraker_port()
        end

      add_printer(%{
        name: name,
        ip: creds.ip,
        mqtt_port: 9883,
        moonraker_port: port,
        username: creds.username,
        password: creds.password,
        device_id: creds.device_id,
        mode_id: creds.mode_id,
        model: creds.model
      })
    end
  end

  def add_printer(attrs) do
    attrs = maybe_assign_port(attrs)

    with {:ok, printer} <- Printers.create_printer(attrs) do
      if printer.enabled, do: _ = start_printer(printer)
      broadcast_fleet_changed()
      {:ok, printer}
    end
  end

  def update_printer(%Printer{} = printer, attrs) do
    old_port = printer.moonraker_port
    old_enabled = printer.enabled

    with {:ok, updated} <- Printers.update_printer(printer, attrs) do
      cond do
        not updated.enabled ->
          _ = stop_printer(updated.id)

        not old_enabled and updated.enabled ->
          _ = start_printer(updated)

        old_port != updated.moonraker_port ->
          _ = restart_printer(updated)

        true ->
          MqttClient.update_printer(updated.id, updated)
      end

      broadcast_fleet_changed()
      {:ok, updated}
    end
  end

  def delete_printer(%Printer{} = printer) do
    _ = stop_printer(printer.id)

    with {:ok, deleted} <- Printers.delete_printer(printer) do
      broadcast_fleet_changed()
      {:ok, deleted}
    end
  end

  def toggle_power(%Printer{power_on_url: on_url, power_off_url: off_url}, action) do
    url = if action == :on, do: on_url, else: off_url

    if is_binary(url) and url != "" do
      Req.get(url, receive_timeout: 5_000)
    else
      {:error, :power_url_not_configured}
    end
  end

  @doc """
  Streams a stored G-code file to the printer's HTTP upload endpoint while
  broadcasting throttled transfer progress on `ReviveKbridge.Printer.State`.
  """
  def upload_gcode_with_progress(_printer_id, _ip, "", _storage_path, _filename), do: {:ok, :skipped}
  def upload_gcode_with_progress(_printer_id, _ip, nil, _storage_path, _filename), do: {:ok, :skipped}

  def upload_gcode_with_progress(printer_id, ip, upload_url, storage_path, filename) do
    started_ms = System.monotonic_time(:millisecond)

    try do
      Uploader.upload_gcode(ip, upload_url, storage_path, filename,
        on_progress: fn progress ->
          State.set_upload_progress(
            printer_id,
            Map.merge(progress, %{filename: filename, started_at_ms: started_ms})
          )
        end
      )
    after
      State.set_upload_progress(printer_id, nil)
    end
  end

  @doc """
  Uploads (when needed) and starts a print job, clearing `file_ready` and
  scheduling a follow-up `file_details` query on success.
  """
  def dispatch_print(%Printer{} = printer, gf, start_opts, already_uploaded? \\ false) do
    st = get_state(printer.id)
    upload_url = (st && st.upload_url) || ""

    upload_result =
      if already_uploaded? or upload_url == "" do
        {:ok, :skipped}
      else
        upload_gcode_with_progress(printer.id, printer.ip, upload_url, gf.storage_path, gf.filename)
      end

    case upload_result do
      {:ok, _} ->
        _ = MqttClient.start_print(printer.id, start_opts)
        _ = State.clear_file_ready(printer.id)

        Task.start(fn ->
          Process.sleep(1_500)
          _ = MqttClient.file_details(printer.id, gf.filename)
        end)

        {:ok, gf.filename}

      {:error, reason} ->
        {:error, {:upload_failed, reason}}
    end
  end

  defp offline_snapshot(%Printer{} = printer) do
    %State{
      printer_id: printer.id,
      name: printer.name,
      ip: printer.ip,
      moonraker_port: printer.moonraker_port,
      model: printer.model,
      connected: false,
      kobra_state: if(printer.enabled, do: "offline", else: "disabled"),
      print_state: "error",
      printer_config: Map.from_struct(printer),
      updated_at: DateTime.utc_now()
    }
  end

  defp maybe_assign_port(attrs) do
    has_port? =
      Map.get(attrs, :moonraker_port) not in [nil, ""] or
        Map.get(attrs, "moonraker_port") not in [nil, ""]

    if has_port? do
      attrs
    else
      port = Printers.next_available_moonraker_port()

      if Enum.any?(Map.keys(attrs), &is_binary/1) do
        Map.put(attrs, "moonraker_port", port)
      else
        Map.put(attrs, :moonraker_port, port)
      end
    end
  end

  defp broadcast_fleet_changed do
    Phoenix.PubSub.broadcast(ReviveKbridge.PubSub, "fleet", :fleet_changed)
  end
end

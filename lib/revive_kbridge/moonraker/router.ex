defmodule ReviveKbridge.Moonraker.Router do
  @moduledoc """
  Per-printer Moonraker HTTP + WebSocket Plug router bound by Bandit on
  `printer.moonraker_port` (e.g., 7125, 7126, ...).
  """

  use Plug.Router
  require Logger

  alias ReviveKbridge.Anycubic.Protocol
  alias ReviveKbridge.{Files, Fleet, GcodeAdapter}
  alias ReviveKbridge.Moonraker.{Objects, Socket}
  alias ReviveKbridge.Printer.{Camera, MqttClient, State}

  plug :put_cors
  plug :match
  plug :fetch_query_params

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    length: 300_000_000,
    json_decoder: Jason

  plug :dispatch

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    printer_id = Keyword.fetch!(opts, :printer_id)
    conn = Plug.Conn.assign(conn, :printer_id, printer_id)
    super(conn, opts)
  end

  options _ do
    send_resp(conn, 204, "")
  end

  get "/" do
    raw_host = if conn.host in [nil, ""], do: "127.0.0.1", else: conn.host
    host = if String.contains?(raw_host, ":"), do: "[#{raw_host}]", else: raw_host
    ui_port = Keyword.get(ReviveKbridgeWeb.Endpoint.config(:http) || [], :port, 7120)
    location = "http://#{host}:#{ui_port}/printers/#{conn.assigns.printer_id}"

    conn
    |> put_resp_header("location", location)
    |> put_resp_content_type("text/html")
    |> send_resp(302, ~s(Redirecting to <a href="#{location}">Cockpit</a>...))
  end

  get "/websocket" do
    host_hdr = conn |> get_req_header("host") |> List.first()

    conn
    |> WebSockAdapter.upgrade(
      Socket,
      %{printer_id: conn.assigns.printer_id, host_header: host_hdr},
      timeout: 60_000
    )
    |> halt()
  end

  get "/server/info" do
    json_result(conn, Objects.server_info())
  end

  get "/printer/info" do
    with_printer_state(conn, fn s -> json_result(conn, Objects.printer_info(s)) end)
  end

  get "/machine/system_info" do
    with_printer_state(conn, fn s -> json_result(conn, Objects.machine_system_info(s)) end)
  end

  get "/machine/update/status" do
    json_result(conn, %{
      "busy" => false,
      "github_rate_limit" => 60,
      "github_requests_remaining" => 60,
      "github_limit_reset_time" => System.system_time(:second) + 3600,
      "version_info" => %{}
    })
  end

  get "/access/api_key" do
    json_result(conn, "revive-kbridge-no-auth-required")
  end

  get "/api/version" do
    json_resp(conn, 200, %{
      "api" => "0.1",
      "server" => "1.10.0",
      "text" => "OctoPrint 1.10.0 (Revive KBridge)"
    })
  end

  get "/api/state" do
    with_printer_state(conn, fn s ->
      json_resp(conn, 200, %{
        "printer_id" => s.printer_id,
        "name" => s.name,
        "model" => s.model,
        "connected" => s.connected,
        "kobra_state" => s.kobra_state,
        "print_state" => s.print_state,
        "camera_url" => s.camera_url,
        "filament_mode" => s.filament_mode,
        "loaded_slot" => s.loaded_slot,
        "ams_slots" => s.ams_slots,
        "ams_boxes" => s.ams_boxes,
        "ace_drying" => s.ace_drying,
        "adapt_kobra_gcode" => Map.get(s.printer_config, :adapt_kobra_gcode, true)
      })
    end)
  end

  get "/printer/objects/list" do
    with_printer_state(conn, fn s ->
      json_result(conn, %{"objects" => s |> Objects.build_printer_objects() |> Map.keys()})
    end)
  end

  get "/printer/objects/query" do
    with_printer_state(conn, fn s ->
      requested =
        case conn.query_params["objects"] do
          raw when is_binary(raw) and raw != "" ->
            raw |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

          _ ->
            Map.keys(conn.query_params)
        end

      json_result(conn, %{
        "status" => Objects.filter_objects(s, requested),
        "eventtime" => System.system_time(:millisecond) / 1000.0
      })
    end)
  end

  match "/printer/objects/subscribe" do
    with_printer_state(conn, fn s ->
      json_result(conn, %{
        "status" => Objects.build_printer_objects(s),
        "eventtime" => System.system_time(:millisecond) / 1000.0
      })
    end)
  end

  get "/server/files/list" do
    with_printer_state(conn, fn s ->
      files =
        if s.filename != "" do
          [
            %{
              "path" => s.filename,
              "modified" => System.system_time(:second) * 1.0,
              "size" => 0,
              "permissions" => "rw"
            }
          ]
        else
          []
        end

      json_result(conn, files)
    end)
  end

  get "/server/files/directory" do
    stored = Files.list_files()

    files =
      Enum.map(stored, fn f ->
        %{
          "path" => f.filename,
          "modified" => System.system_time(:second) * 1.0,
          "size" => f.size_bytes,
          "permissions" => "rw"
        }
      end)

    used = Enum.reduce(stored, 0, &(&1.size_bytes + &2))

    json_result(conn, %{
      "dirs" => [],
      "files" => files,
      "disk_usage" => %{
        "total" => max(1_073_741_824, used + 536_870_912),
        "used" => used,
        "free" => 536_870_912
      }
    })
  end

  get "/server/files/metadata" do
    with_printer_state(conn, fn s ->
      filename = conn.query_params["filename"] || s.filename

      if filename == "" do
        json_result(conn, %{})
      else
        json_result(conn, Objects.file_metadata(s, filename))
      end
    end)
  end

  post "/server/files/upload" do
    handle_upload(conn)
  end

  post "/api/files/local" do
    handle_upload(conn)
  end

  post "/api/files/:_path" do
    handle_upload(conn)
  end

  post "/printer/print/start" do
    with_printer_state(conn, fn s ->
      filename = conn.query_params["filename"] || conn.body_params["filename"] || s.last_uploaded_file

      if filename == "" do
        json_resp(conn, 400, %{"error" => "no filename"})
      else
        gf = Files.get_file_by_filename(filename)

        mapping =
          Protocol.build_auto_ams_box_mapping(
            s.ams_slots,
            s.filament_mode,
            gf && gf.gcode_filaments
          )

        _ =
          MqttClient.start_print(s.printer_id,
            filename: filename,
            url: s.last_upload_url,
            md5: s.last_upload_md5,
            filesize: s.last_upload_size,
            ams_box_mapping: mapping,
            auto_leveling: if(s.printer_config[:auto_leveling], do: 1, else: 0),
            vibration_compensation: if(s.printer_config[:vibration_compensation], do: 1, else: 0)
          )

        json_result(conn, "ok")
      end
    end)
  end

  post "/printer/print/pause" do
    MqttClient.pause(conn.assigns.printer_id)
    json_result(conn, "ok")
  end

  post "/printer/print/resume" do
    MqttClient.resume(conn.assigns.printer_id)
    json_result(conn, "ok")
  end

  post "/printer/print/cancel" do
    MqttClient.cancel(conn.assigns.printer_id)
    json_result(conn, "ok")
  end

  post "/printer/gcode/script" do
    script = conn.query_params["script"] || conn.body_params["script"] || ""
    cmd = script |> String.trim() |> String.upcase()
    pid = conn.assigns.printer_id

    cond do
      cmd in ["PAUSE", "M25"] -> MqttClient.pause(pid)
      cmd in ["RESUME", "M24"] -> MqttClient.resume(pid)
      cmd in ["CANCEL_PRINT", "M524"] -> MqttClient.cancel(pid)
      cmd == "G28" -> MqttClient.home_all(pid)
      cmd in ["M84", "M18"] -> MqttClient.turn_off_motors(pid)
      true -> :ok
    end

    json_result(conn, "ok")
  end

  get "/server/history/list" do
    limit =
      case Integer.parse(conn.query_params["limit"] || "50") do
        {n, _} when n > 0 -> n
        _ -> 50
      end

    json_result(conn, Objects.history_list(conn.assigns.printer_id, limit))
  end

  get "/server/webcams/list" do
    with_printer_state(conn, fn s ->
      host_hdr = conn |> get_req_header("host") |> List.first()
      json_result(conn, Objects.webcams_list(s, host_hdr))
    end)
  end

  get "/server/database/list" do
    json_result(conn, %{"namespaces" => ["lane_data", "mainsail", "obico"]})
  end

  get "/server/database/item" do
    namespace = conn.query_params["namespace"] || ""
    key = conn.query_params["key"] || ""

    with_printer_state(conn, fn s ->
      cond do
        namespace == "lane_data" ->
          slot_profiles = Map.get(s.printer_config, :slot_profiles, %{}) || %{}
          lane_data = Protocol.build_lane_data(s.ams_slots, slot_profiles)

          json_result(conn, %{
            "namespace" => "lane_data",
            "key" => key,
            "value" => lane_data
          })

        namespace in ["AFC", "afc-install", "happy_hare"] ->
          json_result(conn, %{"namespace" => namespace, "key" => key, "value" => nil})

        namespace == "mainsail" and key == "presets" ->
          json_result(conn, %{
            "namespace" => "mainsail",
            "key" => "presets",
            "value" => %{"presets" => %{}}
          })

        namespace == "mainsail" ->
          json_result(conn, %{"namespace" => "mainsail", "key" => key, "value" => %{}})

        namespace == "obico" ->
          val = State.get_kv(s.printer_id, "obico", key)
          json_result(conn, %{"namespace" => "obico", "key" => key, "value" => val})

        true ->
          case State.get_kv(s.printer_id, namespace, key) do
            nil ->
              json_resp(conn, 404, %{"error" => %{"code" => 404, "message" => "Namespace '#{namespace}' not found"}})

            val ->
              json_result(conn, %{"namespace" => namespace, "key" => key, "value" => val})
          end
      end
    end)
  end

  post "/server/database/item" do
    namespace = conn.body_params["namespace"] || conn.query_params["namespace"] || ""
    key = conn.body_params["key"] || conn.query_params["key"] || ""
    value = conn.body_params["value"]

    if namespace != "" and key != "" do
      State.put_kv(conn.assigns.printer_id, namespace, key, value)
      json_result(conn, %{"namespace" => namespace, "key" => key, "value" => value})
    else
      json_resp(conn, 400, %{"error" => %{"code" => 400, "message" => "namespace + key required"}})
    end
  end

  get "/serve/:filename" do
    case Files.get_file_by_filename(filename) do
      nil ->
        send_resp(conn, 404, "Not found")

      gf ->
        if File.exists?(gf.storage_path) do
          conn
          |> put_resp_content_type("application/octet-stream")
          |> send_file(200, gf.storage_path)
        else
          send_resp(conn, 404, "File missing")
        end
    end
  end

  get "/api/camera/snapshot" do
    case Camera.get_snapshot(conn.assigns.printer_id) do
      jpeg when is_binary(jpeg) and byte_size(jpeg) > 0 ->
        conn
        |> put_resp_content_type("image/jpeg")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, jpeg)

      _ ->
        send_resp(conn, 503, "Camera unavailable")
    end
  end

  get "/api/camera/stream" do
    pid = conn.assigns.printer_id

    case Camera.subscribe(pid) do
      :ok ->
        conn =
          conn
          |> put_resp_header("content-type", "multipart/x-mixed-replace; boundary=frame")
          |> put_resp_header("cache-control", "no-store")
          |> send_chunked(200)

        stream_mjpeg_loop(conn, pid)

      _ ->
        send_resp(conn, 503, "Camera unavailable")
    end
  end

  match _ do
    json_resp(conn, 404, %{"error" => "not found"})
  end

  defp stream_mjpeg_loop(conn, printer_id) do
    receive do
      {:camera_frame, ^printer_id, jpeg} ->
        chunk_data =
          "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: #{byte_size(jpeg)}\r\n\r\n" <>
            jpeg <> "\r\n"

        case Plug.Conn.chunk(conn, chunk_data) do
          {:ok, conn} ->
            stream_mjpeg_loop(conn, printer_id)

          {:error, _} ->
            Camera.unsubscribe(printer_id)
            conn
        end
    after
      15_000 ->
        Camera.unsubscribe(printer_id)
        conn
    end
  end

  defp handle_upload(conn) do
    upload =
      conn.body_params["file"] || conn.body_params["gcode"] || conn.body_params["upload_file"]

    case upload do
      %Plug.Upload{path: tmp_path, filename: orig_name} ->
        remote_name = resolve_upload_filename(conn.body_params["path"], orig_name)

        if not printable_ext?(remote_name) do
          json_resp(conn, 400, %{"error" => "only .gcode and .bgcode files are allowed"})
        else
          pid = conn.assigns.printer_id
          binary = File.read!(tmp_path)
          s = Fleet.get_state(pid)
          adapt? = if s, do: Map.get(s.printer_config, :adapt_kobra_gcode, true) != false, else: true

          {store_binary, adapt_stats} =
            if adapt? do
              GcodeAdapter.adapt(binary, remote_name)
            else
              {binary,
               %{
                 adapted?: false,
                 accel_rewritten: 0,
                 pa_rewritten: 0,
                 metadata_injected?: false,
                 m75_injected?: false,
                 z_sync_injected?: false,
                 skipped_binary?: false
               }}
            end

          if adapt_stats.adapted? do
            Logger.info(
              "[Moonraker #{pid}] Adapted #{remote_name} for Kobra firmware (M204: #{adapt_stats.accel_rewritten}, M900: #{adapt_stats.pa_rewritten}, meta: #{adapt_stats.metadata_injected?}, M75: #{adapt_stats.m75_injected?}, Z-sync: #{adapt_stats.z_sync_injected?})"
            )
          end

          started_ms = System.monotonic_time(:millisecond)

          State.set_upload_progress(pid, %{
            filename: remote_name,
            phase: :preparing,
            sent_bytes: 0,
            total_bytes: byte_size(store_binary),
            speed_bps: 0,
            started_at_ms: started_ms
          })

          upload_outcome =
            try do
              {:ok, gf} = Files.store_upload(remote_name, store_binary)
              s = s || Fleet.get_state(pid)

              host_hdr =
                conn |> get_req_header("host") |> List.first() || "127.0.0.1:#{s.moonraker_port}"

              serve_url = "http://#{host_hdr}/serve/#{URI.encode(gf.filename)}"

              State.record_upload(pid, %{
                last_uploaded_file: gf.filename,
                last_upload_url: serve_url,
                last_upload_md5: gf.md5,
                last_upload_size: gf.size_bytes,
                slicer_time: gf.est_print_time_sec,
                layer_height: gf.layer_height,
                first_layer_height: gf.first_layer_height,
                thumbnail_b64: gf.thumbnail_b64
              })

              case Fleet.upload_gcode_with_progress(pid, s.ip, s.upload_url, gf.storage_path, gf.filename) do
                {:ok, _} -> {:ok, gf, s, host_hdr, serve_url}
                {:error, reason} -> {:error, reason}
              end
            after
              State.set_upload_progress(pid, nil)
            end

          case upload_outcome do
            {:error, reason} ->
              Logger.warning("[Moonraker #{pid}] Failed forwarding #{remote_name} to printer: #{inspect(reason)}")
              json_resp(conn, 502, %{"error" => "printer upload failed: #{inspect(reason)}"})

            {:ok, gf, s, host_hdr, serve_url} ->
              Task.start(fn -> MqttClient.file_details(pid, gf.filename) end)

              auto_print =
                String.downcase(to_string(conn.body_params["print"] || conn.query_params["print"] || "false")) ==
                  "true"

              extra_resp =
                if auto_print do
                  case Protocol.check_filament_mismatch(gf.gcode_filaments, s.ams_slots) do
                    [_ | _] = mismatches ->
                      State.record_upload(pid, %{file_ready: gf.filename, filament_mismatch: mismatches})
                      %{"filament_mismatch" => true, "mismatch_details" => mismatches}

                    [] ->
                      State.record_upload(pid, %{file_ready: "", filament_mismatch: []})

                      mapping =
                        case Protocol.build_auto_ams_box_mapping(s.ams_slots, s.filament_mode, gf.gcode_filaments) do
                          [] ->
                            {channels, assignments} =
                              Protocol.default_slot_assignments(gf.gcode_filaments, s.ams_slots)

                            entries =
                              channels
                              |> Enum.with_index()
                              |> Enum.map(fn {ch, idx} ->
                                pidx = ch["slot_index"] || idx

                                %{
                                  "paint_index" => pidx,
                                  "slot_index" => Map.get(assignments, pidx, -1),
                                  "is_used" => ch["is_used"] != false,
                                  "paint_color" => Protocol.hex_to_rgba(ch["color_hex"] || "#FFFFFF"),
                                  "material" => ch["material"] || "PLA"
                                }
                              end)

                            Protocol.build_assigned_ams_box_mapping(entries, s.ams_slots, s.filament_mode)

                          m ->
                            m
                        end

                      _ =
                        MqttClient.start_print(pid,
                          filename: gf.filename,
                          url: serve_url,
                          md5: gf.md5,
                          filesize: gf.size_bytes,
                          ams_box_mapping: mapping,
                          auto_leveling: if(s.printer_config[:auto_leveling], do: 1, else: 0),
                          vibration_compensation: if(s.printer_config[:vibration_compensation], do: 1, else: 0)
                        )

                      %{}
                  end
                else
                  State.record_upload(pid, %{file_ready: gf.filename, filament_mismatch: []})
                  %{}
                end

              body =
                Map.merge(
                  %{
                    "done" => true,
                    "files" => %{
                      "local" => %{
                        "name" => gf.filename,
                        "origin" => "local",
                        "path" => gf.filename,
                        "refs" => %{
                          "download" => "http://#{host_hdr}/api/files/local/#{URI.encode(gf.filename)}",
                          "resource" => "http://#{host_hdr}/api/files/local/#{URI.encode(gf.filename)}"
                        }
                      }
                    },
                    "result" => %{
                      "item" => %{"path" => gf.filename, "root" => "gcodes"},
                      "action" => "create_file"
                    }
                  },
                  extra_resp
                )

              json_resp(conn, 201, body)
          end
        end

      _ ->
        json_resp(conn, 400, %{"error" => "no file received"})
    end
  end

  defp resolve_upload_filename(path_param, orig_name) do
    path = if is_binary(path_param), do: String.trim(path_param), else: ""
    orig = if is_binary(orig_name), do: String.trim(orig_name), else: ""

    cond do
      path != "" and printable_ext?(path) -> Path.basename(path)
      orig != "" -> Path.basename(orig)
      path != "" -> Path.basename(path)
      true -> "upload.gcode"
    end
  end

  defp printable_ext?(name) do
    lower = String.downcase(name)
    String.ends_with?(lower, ".gcode") or String.ends_with?(lower, ".bgcode")
  end

  defp with_printer_state(conn, fun) do
    case Fleet.get_state(conn.assigns.printer_id) do
      nil -> json_resp(conn, 404, %{"error" => "printer not found"})
      state -> fun.(state)
    end
  end

  defp put_cors(conn, _opts) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, POST, DELETE, OPTIONS")
    |> put_resp_header("access-control-allow-headers", "Content-Type")
  end

  defp json_result(conn, payload), do: json_resp(conn, 200, %{"result" => payload})

  defp json_resp(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data))
  end
end

defmodule ReviveKbridgeWeb.FilesLive do
  use ReviveKbridgeWeb, :live_view

  alias ReviveKbridge.{Files, Fleet, GcodeAdapter, GcodeMeta, Jobs, Printers}
  alias ReviveKbridge.Printer.MqttClient
  alias ReviveKbridgeWeb.PrintDialog

  @thumb_cache :revive_kbridge_thumb_cache

  @impl true
  def mount(_params, _session, socket) do
    printers = Printers.list_printers()
    first_printer_id = case printers do
      [p | _] -> p.id
      [] -> nil
    end

    {:ok,
     socket
     |> assign(:tab, :library)
     |> assign(:files, Files.list_files())
     |> assign(:latest_jobs, Jobs.latest_jobs_by_file())
     |> assign(:printers, printers)
     |> assign(:jobs, Jobs.list_jobs(limit: 25))
     |> assign(:search, "")
     |> assign(:sort, "newest")
     |> assign(:preview_file, nil)
     |> assign(:print_dialog, nil)
     |> assign(:selected_printer_id, first_printer_id)
     |> assign(:printer_files, [])
     |> assign(:printer_files_loading, false)
     |> assign(:printer_files_error, nil)
     |> assign(:printer_thumbs, %{})
     |> assign(:thumb_queue, [])
     |> assign(:thumb_inflight, nil)
     |> assign(:adapt_kobra_gcode, true)
     |> allow_upload(:gcode, accept: ~w(.gcode .bgcode), max_entries: 5, max_file_size: 300_000_000)}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => "printer"}, socket) do
    socket = assign(socket, :tab, :printer)

    socket =
      if socket.assigns.printer_files == [] and not socket.assigns.printer_files_loading do
        load_printer_files(socket)
      else
        maybe_pump_thumb_queue(socket)
      end

    {:noreply, socket}
  end

  def handle_event("switch_tab", %{"tab" => "library"}, socket) do
    {:noreply, assign(socket, :tab, :library)}
  end

  def handle_event("filter_library", params, socket) do
    {:noreply,
     socket
     |> assign(:search, Map.get(params, "search", socket.assigns.search))
     |> assign(:sort, Map.get(params, "sort", socket.assigns.sort))}
  end

  def handle_event("open_preview", %{"id" => id_str}, socket) do
    with {id, ""} <- Integer.parse(id_str),
         gf when not is_nil(gf) <- Files.get_file(id) do
      {:noreply, assign(socket, :preview_file, {:library, gf})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("open_printer_preview", %{"filename" => filename}, socket) do
    rec = Enum.find(socket.assigns.printer_files, &(&1["filename"] == filename))

    if rec do
      thumb = Map.get(socket.assigns.printer_thumbs, filename, "")
      {:noreply, assign(socket, :preview_file, {:printer, rec, thumb, socket.assigns.selected_printer_id})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_preview", _params, socket) do
    {:noreply, assign(socket, :preview_file, nil)}
  end

  def handle_event("select_printer", %{"printer_id" => pid_str}, socket) do
    case Integer.parse(pid_str) do
      {pid, ""} ->
        {:noreply,
         socket
         |> assign(:selected_printer_id, pid)
         |> assign(:printer_files, [])
         |> assign(:printer_thumbs, %{})
         |> assign(:thumb_queue, [])
         |> assign(:thumb_inflight, nil)
         |> load_printer_files()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("refresh_printer_files", _params, socket) do
    {:noreply, load_printer_files(socket)}
  end

  def handle_event("delete_printer_file", %{"filename" => filename}, socket) do
    pid = socket.assigns.selected_printer_id
    live_pid = self()

    if pid do
      Task.start(fn ->
        res = MqttClient.delete_local_files(pid, [filename])
        send(live_pid, {:printer_file_deleted, pid, filename, res})
      end)
    end

    {:noreply, socket}
  end

  def handle_event("validate_upload", params, socket) do
    socket =
      if Map.has_key?(params, "adapt_kobra_gcode") do
        assign(socket, :adapt_kobra_gcode, params["adapt_kobra_gcode"] != "false")
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("save_upload", params, socket) do
    adapt? = Map.get(params, "adapt_kobra_gcode", to_string(socket.assigns.adapt_kobra_gcode)) != "false"

    saved =
      consume_uploaded_entries(socket, :gcode, fn %{path: tmp_path}, entry ->
        binary = File.read!(tmp_path)

        {store_binary, stats} =
          if adapt? do
            GcodeAdapter.adapt(binary, entry.client_name)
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

        {:ok, gf} = Files.store_upload(entry.client_name, store_binary)
        {:ok, {gf, stats}}
      end)

    {total_accel, total_pa, any_meta?, any_m75?, any_z?} =
      Enum.reduce(saved, {0, 0, false, false, false}, fn {_gf, stats}, {acc_a, acc_p, m?, m75?, z?} ->
        {
          acc_a + stats.accel_rewritten,
          acc_p + stats.pa_rewritten,
          m? or stats.metadata_injected?,
          m75? or stats.m75_injected?,
          z? or stats.z_sync_injected?
        }
      end)

    extras =
      []
      |> then(fn l -> if total_accel > 0, do: l ++ ["M204: #{total_accel}"], else: l end)
      |> then(fn l -> if total_pa > 0, do: l ++ ["M900: #{total_pa}"], else: l end)
      |> then(fn l -> if any_meta?, do: l ++ ["Anycubic metadata"], else: l end)
      |> then(fn l -> if any_m75?, do: l ++ ["M75"], else: l end)
      |> then(fn l -> if any_z?, do: l ++ ["Z-sync"], else: l end)

    flash_msg =
      if extras != [] do
        "Uploaded #{length(saved)} file(s) (adapted #{Enum.join(extras, ", ")})"
      else
        "Uploaded #{length(saved)} file(s)"
      end

    {:noreply,
     socket
     |> assign(:adapt_kobra_gcode, adapt?)
     |> assign(:files, Files.list_files())
     |> assign(:latest_jobs, Jobs.latest_jobs_by_file())
     |> put_flash(:info, flash_msg)}
  end

  def handle_event("delete_file", %{"id" => id_str}, socket) do
    case Files.get_file(String.to_integer(id_str)) do
      nil ->
        {:noreply, socket}

      gf ->
        {:ok, _} = Files.delete_file(gf)

        preview_file =
          case socket.assigns.preview_file do
            {:library, %{id: id}} when id == gf.id -> nil
            other -> other
          end

        {:noreply,
         socket
         |> assign(:files, Files.list_files())
         |> assign(:latest_jobs, Jobs.latest_jobs_by_file())
         |> assign(:preview_file, preview_file)
         |> put_flash(:info, "Deleted #{gf.filename}")}
    end
  end

  def handle_event("print_on", %{"file_id" => fid_str, "printer_id" => pid_str}, socket) do
    with {fid, ""} <- Integer.parse(fid_str),
         {pid, ""} <- Integer.parse(pid_str),
         gf when not is_nil(gf) <- Files.get_file(fid),
         printer when not is_nil(printer) <- Printers.get_printer(pid) do
      st = Fleet.get_state(pid)
      dialog = PrintDialog.init_dialog(gf, printer, st)

      {:noreply,
       socket
       |> assign(:preview_file, nil)
       |> assign(:print_dialog, dialog)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Select a valid printer and file")}
    end
  end

  def handle_event("close_print_dialog", _params, socket) do
    {:noreply, assign(socket, :print_dialog, nil)}
  end

  def handle_event("update_print_dialog", params, socket) do
    case socket.assigns.print_dialog do
      nil ->
        {:noreply, socket}

      dialog ->
        next_dialog =
          with pid_str when is_binary(pid_str) <- params["printer_id"],
               {pid, ""} <- Integer.parse(pid_str),
               true <- pid != dialog.printer_id,
               printer when not is_nil(printer) <- Printers.get_printer(pid) do
            PrintDialog.refresh_printer(dialog, printer, Fleet.get_state(pid))
            |> PrintDialog.update_from_params(Map.delete(params, "slot"))
          else
            _ -> PrintDialog.update_from_params(dialog, params)
          end

        {:noreply, assign(socket, :print_dialog, next_dialog)}
    end
  end

  def handle_event("toggle_print_dialog_objects", _params, socket) do
    case socket.assigns.print_dialog do
      nil -> {:noreply, socket}
      dialog -> {:noreply, assign(socket, :print_dialog, %{dialog | show_objects: not dialog.show_objects})}
    end
  end

  def handle_event("toggle_print_dialog_skip", %{"name" => name}, socket) do
    case socket.assigns.print_dialog do
      nil -> {:noreply, socket}
      dialog -> {:noreply, assign(socket, :print_dialog, PrintDialog.toggle_skip_object(dialog, name))}
    end
  end

  def handle_event("confirm_print_dialog", params, socket) do
    case socket.assigns.print_dialog do
      nil ->
        {:noreply, socket}

          dialog ->
        dialog = PrintDialog.update_from_params(dialog, params)
        printer = Printers.get_printer(dialog.printer_id)
        missing = PrintDialog.missing_compatible_count(dialog)
        st = printer && Fleet.get_state(printer.id)

        cond do
          is_nil(printer) ->
            {:noreply, put_flash(socket, :error, "Printer no longer exists")}

          st && st.upload_progress != nil ->
            {:noreply,
             socket
             |> assign(:print_dialog, dialog)
             |> put_flash(:error, "A transfer to #{printer.name} is already in progress")}

          dialog.loaded_slots != [] and missing > 0 ->
            {:noreply,
             socket
             |> assign(:print_dialog, dialog)
             |> put_flash(:error, "Assign compatible loaded slots for all #{missing} used filament channel(s)")}

          true ->
            gf = dialog.file
            {_mapping, _excluded, opts} = PrintDialog.build_start_print_opts(dialog, printer)

            {:noreply,
             socket
             |> assign(:print_dialog, nil)
             |> start_async(:dispatch_print, fn ->
               {Fleet.dispatch_print(printer, gf, opts), printer.name}
             end)}
        end
    end
  end

  @impl true
  def handle_async(:dispatch_print, {:ok, {{:ok, filename}, printer_name}}, socket) do
    {:noreply, put_flash(socket, :info, "Dispatched #{filename} to #{printer_name}")}
  end

  def handle_async(:dispatch_print, {:ok, {{:error, {:upload_failed, reason}}, printer_name}}, socket) do
    {:noreply, put_flash(socket, :error, "Failed uploading to #{printer_name}: #{inspect(reason)}")}
  end

  def handle_async(:dispatch_print, {:exit, reason}, socket) do
    {:noreply, put_flash(socket, :error, "Failed dispatching print: #{inspect(reason)}")}
  end

  @impl true
  def handle_info({:printer_files_loaded, pid, res}, socket) do
    if pid != socket.assigns.selected_printer_id do
      {:noreply, socket}
    else
      case res do
        {:ok, %{"code" => 200, "data" => data}} ->
          records =
            (data["records"] || [])
            |> Enum.reject(&(&1["is_dir"] in [true, 1]))
            |> Enum.sort_by(&(-(&1["timestamp"] || 0)))

          {thumbs, queue} = partition_cached_thumbs(pid, records)

          socket =
            socket
            |> assign(:printer_files_loading, false)
            |> assign(:printer_files_error, nil)
            |> assign(:printer_files, records)
            |> assign(:printer_thumbs, thumbs)
            |> assign(:thumb_queue, queue)
            |> assign(:thumb_inflight, nil)
            |> maybe_pump_thumb_queue()

          {:noreply, socket}

        {:ok, %{"data" => %{"records" => records}}} when is_list(records) ->
          files =
            records
            |> Enum.reject(&(&1["is_dir"] in [true, 1]))
            |> Enum.sort_by(&(-(&1["timestamp"] || 0)))

          {thumbs, queue} = partition_cached_thumbs(pid, files)

          socket =
            socket
            |> assign(:printer_files_loading, false)
            |> assign(:printer_files_error, nil)
            |> assign(:printer_files, files)
            |> assign(:printer_thumbs, thumbs)
            |> assign(:thumb_queue, queue)
            |> assign(:thumb_inflight, nil)
            |> maybe_pump_thumb_queue()

          {:noreply, socket}

        {:ok, payload} ->
          msg = payload["msg"] || "Printer rejected file listing (code=#{inspect(payload["code"])})"

          {:noreply,
           socket
           |> assign(:printer_files_loading, false)
           |> assign(:printer_files_error, msg)
           |> assign(:printer_files, [])}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:printer_files_loading, false)
           |> assign(:printer_files_error, "Printer unreachable (#{inspect(reason)})")
           |> assign(:printer_files, [])}
      end
    end
  end

  def handle_info({:printer_thumb_loaded, pid, filename, thumb}, socket) do
    if pid != socket.assigns.selected_printer_id do
      {:noreply, socket}
    else
      if thumb != "", do: put_cached_thumb(pid, filename, thumb)

      thumbs = Map.put(socket.assigns.printer_thumbs, filename, thumb)

      preview_file =
        case socket.assigns.preview_file do
          {:printer, %{"filename" => ^filename} = rec, _old_thumb, ^pid} ->
            {:printer, rec, thumb, pid}

          other ->
            other
        end

      socket =
        socket
        |> assign(:printer_thumbs, thumbs)
        |> assign(:preview_file, preview_file)
        |> assign(:thumb_inflight, nil)
        |> maybe_pump_thumb_queue()

      {:noreply, socket}
    end
  end

  def handle_info({:printer_file_deleted, pid, filename, res}, socket) do
    if pid != socket.assigns.selected_printer_id do
      {:noreply, socket}
    else
      case res do
        {:ok, %{"state" => "success"}} ->
          files = Enum.reject(socket.assigns.printer_files, &(&1["filename"] == filename))

          {:noreply,
           socket
           |> assign(:printer_files, files)
           |> put_flash(:info, "Deleted #{filename} from printer")}

        {:ok, %{"code" => 200}} ->
          files = Enum.reject(socket.assigns.printer_files, &(&1["filename"] == filename))

          {:noreply,
           socket
           |> assign(:printer_files, files)
           |> put_flash(:info, "Deleted #{filename} from printer")}

        other ->
          {:noreply, put_flash(socket, :error, "Delete on printer failed: #{inspect(other)}")}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp load_printer_files(socket) do
    pid = socket.assigns.selected_printer_id
    live_pid = self()

    if is_nil(pid) do
      assign(socket, printer_files_loading: false, printer_files_error: "No printers configured", printer_files: [])
    else
      Task.start(fn ->
        res = MqttClient.list_local_files(pid)
        send(live_pid, {:printer_files_loaded, pid, res})
      end)

      assign(socket,
        printer_files_loading: true,
        printer_files_error: nil,
        thumb_queue: [],
        thumb_inflight: nil
      )
    end
  end

  defp maybe_pump_thumb_queue(%{assigns: %{tab: :printer, thumb_inflight: nil, thumb_queue: [next | rest]}} = socket) do
    pid = socket.assigns.selected_printer_id
    live_pid = self()

    if pid do
      Task.start(fn ->
        thumb =
          case MqttClient.file_details(pid, next) do
            {:ok, payload} ->
              details = get_in(payload, ["data", "file_details"]) || %{}
              details["thumbnail"] || details["png_image"] || ""

            _ ->
              ""
          end

        send(live_pid, {:printer_thumb_loaded, pid, next, thumb})
      end)

      socket
      |> assign(:thumb_queue, rest)
      |> assign(:thumb_inflight, next)
    else
      socket
    end
  end

  defp maybe_pump_thumb_queue(socket), do: socket

  defp partition_cached_thumbs(pid, records) do
    Enum.reduce(records, {%{}, []}, fn rec, {thumbs_acc, queue_acc} ->
      fn_name = rec["filename"]

      case get_cached_thumb(pid, fn_name) do
        {:ok, thumb} -> {Map.put(thumbs_acc, fn_name, thumb), queue_acc}
        :miss -> {thumbs_acc, queue_acc ++ [fn_name]}
      end
    end)
  end

  defp get_cached_thumb(pid, filename) do
    if :ets.whereis(@thumb_cache) != :undefined do
      case :ets.lookup(@thumb_cache, {pid, filename}) do
        [{_, thumb}] -> {:ok, thumb}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp put_cached_thumb(pid, filename, thumb) do
    if :ets.whereis(@thumb_cache) != :undefined do
      :ets.insert(@thumb_cache, {{pid, filename}, thumb})
    end
  end

  defp filtered_files(files, search, sort) do
    q = search |> String.trim() |> String.downcase()

    files
    |> Enum.filter(fn f ->
      q == "" or String.contains?(String.downcase(f.filename), q)
    end)
    |> sort_files(sort)
  end

  defp sort_files(files, "name"), do: Enum.sort_by(files, &String.downcase(&1.filename))

  defp sort_files(files, "shortest") do
    Enum.sort_by(files, fn f ->
      if f.est_print_time_sec > 0, do: f.est_print_time_sec, else: 999_999_999
    end)
  end

  defp sort_files(files, "largest"), do: Enum.sort_by(files, &(-&1.size_bytes))
  defp sort_files(files, _newest), do: files

  defp format_timestamp(ts) when is_integer(ts) and ts > 0 do
    sec = if ts > 10_000_000_000, do: div(ts, 1000), else: ts

    case DateTime.from_unix(sec) do
      {:ok, dt} -> Calendar.strftime(dt, "%Y-%m-%d %H:%M")
      _ -> "--"
    end
  end

  defp format_timestamp(_), do: "--"

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :visible_files, filtered_files(assigns.files, assigns.search, assigns.sort))

    ~H"""
    <div class="space-y-8">
      <div class="flex flex-wrap items-center justify-between gap-4">
        <div>
          <h1 class="text-2xl font-semibold tracking-tight text-white">G-Code Library &amp; History</h1>
          <p class="text-sm text-slate-400">
            Shared G-code repository with embedded model previews — dispatch any plate to any printer.
          </p>
        </div>

        <div class="inline-flex rounded-xl border border-slate-800 bg-slate-900 p-1 text-xs font-medium">
          <button
            type="button"
            phx-click="switch_tab"
            phx-value-tab="library"
            class={"rounded-lg px-3.5 py-1.5 transition cursor-pointer #{if @tab == :library, do: "bg-violet-600 text-white", else: "text-slate-300 hover:text-white"}"}
          >
            Bridge Library (<%= length(@files) %>)
          </button>
          <button
            type="button"
            phx-click="switch_tab"
            phx-value-tab="printer"
            class={"rounded-lg px-3.5 py-1.5 transition cursor-pointer #{if @tab == :printer, do: "bg-violet-600 text-white", else: "text-slate-300 hover:text-white"}"}
          >
            On Printer
          </button>
        </div>
      </div>

      <%!-- Live G-Code Transfer Indicator(s) --%>
      <div :if={Enum.any?(assigns[:nav_printers] || [], & &1.upload_progress)} class="space-y-3">
        <.upload_progress_banner
          :for={p <- Enum.filter(assigns[:nav_printers] || [], & &1.upload_progress)}
          id={"files-upload-progress-#{p.printer_id}"}
          progress={p.upload_progress}
          printer_name={p.name}
        />
      </div>

      <%!-- Bridge Library Tab --%>
      <div :if={@tab == :library} class="space-y-6">
        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-5">
          <form id="gcode-upload-form" phx-submit="save_upload" phx-change="validate_upload" class="flex flex-wrap items-center justify-between gap-4">
            <div class="space-y-2">
              <label class="block text-sm font-medium text-slate-200">Upload .gcode / .bgcode</label>
              <.live_file_input upload={@uploads.gcode} class="text-xs text-slate-300 file:mr-3 file:rounded-lg file:border-0 file:bg-slate-800 file:px-3 file:py-1.5 file:text-xs file:font-semibold file:text-white hover:file:bg-slate-700" />
              <div class="flex flex-wrap items-center gap-2 text-xs text-slate-300">
                <label class="inline-flex items-center gap-2 cursor-pointer">
                  <input type="hidden" name="adapt_kobra_gcode" value="false" />
                  <input
                    type="checkbox"
                    name="adapt_kobra_gcode"
                    value="true"
                    checked={@adapt_kobra_gcode}
                    class="rounded border-slate-600 bg-slate-950 text-violet-500"
                  />
                  <span>Adapt Klipper G-code (M204 / M900)</span>
                </label>
                <span
                  title="Rewrites OrcaSlicer Klipper SET_VELOCITY_LIMIT ACCEL= and SET_PRESSURE_ADVANCE ADVANCE= to M204 S and M900 K, synthesizes Anycubic flush-matrix/touchscreen metadata (paint_info, project_info, exclude_object, ams_info, statistics), injects M75 after initial T0, and prepends Layer-1 object-skip Z-sync — matching Anycubic Slicer Next 2.0.0.7 on Kobra X & Kobra 4 while keeping SQUARE_CORNER_VELOCITY intact and skipping .bgcode files."
                  class="inline-flex h-4 w-4 items-center justify-center rounded-full border border-slate-600 text-[10px] font-semibold text-slate-400 cursor-help"
                >
                  ?
                </span>
                <.link navigate={~p"/gcode-adapter"} class="text-violet-400 hover:text-violet-300 hover:underline">
                  Why?
                </.link>
              </div>
            </div>
            <button
              type="submit"
              disabled={@uploads.gcode.entries == []}
              class="rounded-lg bg-violet-600 px-4 py-2 text-sm font-semibold text-white hover:bg-violet-500 disabled:opacity-40 cursor-pointer"
            >
              Save to Library
            </button>
          </form>
        </div>

        <form id="library-filter-form" phx-change="filter_library" class="flex flex-wrap items-center gap-3">
          <input
            type="text"
            name="search"
            value={@search}
            phx-debounce="150"
            placeholder="Search G-code files…"
            class="min-w-56 flex-1 rounded-xl border border-slate-800 bg-slate-900 px-3.5 py-2 text-sm text-white placeholder-slate-500 focus:border-violet-500 focus:outline-none"
          />
          <select
            name="sort"
            class="rounded-xl border border-slate-800 bg-slate-900 px-3 py-2 text-sm text-slate-200 focus:border-violet-500 focus:outline-none"
          >
            <option value="newest" selected={@sort == "newest"}>Newest first</option>
            <option value="name" selected={@sort == "name"}>Name (A–Z)</option>
            <option value="shortest" selected={@sort == "shortest"}>Shortest print</option>
            <option value="largest" selected={@sort == "largest"}>Largest file</option>
          </select>
        </form>

        <div
          :if={@visible_files == []}
          class="rounded-2xl border border-dashed border-slate-800 bg-slate-900/40 p-10 text-center text-sm text-slate-400"
        >
          <%= if @files == [], do: "No G-code files in the library yet. Upload a .gcode / .bgcode above.", else: "No files match \"#{@search}\"." %>
        </div>

        <div :if={@visible_files != []} class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4">
          <div
            :for={gf <- @visible_files}
            class="group flex flex-col overflow-hidden rounded-2xl border border-slate-800 bg-slate-900/80 transition hover:border-slate-700"
          >
            <% thumb_uri = GcodeMeta.thumbnail_data_uri(gf.thumbnail_b64) %>
            <% last_job = Map.get(@latest_jobs, gf.id) %>
            <button
              type="button"
              phx-click="open_preview"
              phx-value-id={gf.id}
              title="Click for full model preview & metadata"
              class="relative h-40 w-full overflow-hidden border-b border-slate-800 bg-slate-950/90 flex items-center justify-center cursor-pointer"
            >
              <img
                :if={thumb_uri != ""}
                src={thumb_uri}
                alt={gf.filename}
                class="h-full w-full object-contain p-2 transition duration-200 group-hover:scale-105"
              />
              <div :if={thumb_uri == ""} class="flex flex-col items-center gap-1 text-slate-500">
                <span class="text-2xl">🧊</span>
                <span class="text-[11px]">No Embedded Preview</span>
              </div>

              <span
                :if={last_job && last_job.status == "completed"}
                title="Last print completed"
                class="absolute top-2.5 right-2.5 rounded-full bg-emerald-500/90 px-2 py-0.5 text-[10px] font-bold text-slate-950 shadow"
              >
                ✓
              </span>
              <span
                :if={last_job && last_job.status in ["cancelled", "error"]}
                title={"Last print: #{last_job.status}"}
                class="absolute top-2.5 right-2.5 rounded-full bg-rose-500/90 px-2 py-0.5 text-[10px] font-bold text-white shadow"
              >
                ✗
              </span>

              <span
                :if={gf.layer_height > 0}
                class="absolute bottom-2 left-2 rounded bg-black/75 px-1.5 py-0.5 font-mono text-[10px] text-slate-300"
              >
                <%= gf.layer_height %>mm
              </span>

              <div :if={gf.gcode_filaments != []} class="absolute bottom-2 right-2 flex -space-x-1">
                <span
                  :for={fil <- Enum.take(gf.gcode_filaments, 4)}
                  title={"#{fil["material"]} (#{fil["color_hex"]})"}
                  class="h-3.5 w-3.5 rounded-full border border-slate-950 shadow"
                  style={"background-color: #{fil["color_hex"] || "#fff"}"}
                >
                </span>
              </div>
            </button>

            <div class="flex flex-1 flex-col gap-2.5 p-4">
              <div class="flex items-start justify-between gap-2">
                <button
                  type="button"
                  phx-click="open_preview"
                  phx-value-id={gf.id}
                  title={gf.filename}
                  class="min-w-0 flex-1 truncate text-left text-sm font-semibold text-white hover:text-violet-300 cursor-pointer"
                >
                  <%= gf.filename %>
                </button>
              </div>

              <div class="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-xs text-slate-400">
                <span>⏱ <%= format_duration(gf.est_print_time_sec) %></span>
                <span>·</span>
                <span><%= format_bytes(gf.size_bytes) %></span>
                <span :if={gf.layer_count > 0}>· <%= gf.layer_count %>L</span>
              </div>

              <div class="text-[11px]">
                <%= cond do %>
                  <% last_job && last_job.status == "completed" -> %>
                    <span class="text-emerald-400">✓ Last run: <%= format_duration(last_job.duration_sec) %></span>
                  <% last_job -> %>
                    <span class="text-rose-400">✗ Last run: <%= last_job.status %></span>
                  <% true -> %>
                    <span class="text-slate-500">Never printed</span>
                <% end %>
              </div>

              <div :if={gf.gcode_filaments != []} class="flex flex-wrap gap-1">
                <span
                  :for={fil <- gf.gcode_filaments}
                  class="inline-flex items-center gap-1 rounded border border-slate-800 bg-slate-950 px-1.5 py-0.5 text-[10px] text-slate-300"
                >
                  <span class="h-2.5 w-2.5 rounded-full" style={"background-color: #{fil["color_hex"] || "#fff"}"}></span>
                  <%= fil["material"] %>
                </span>
              </div>

              <div class="mt-auto space-y-2 pt-2 border-t border-slate-800/80">
                <form :if={@printers != []} phx-submit="print_on" class="flex items-center gap-1.5">
                  <input type="hidden" name="file_id" value={gf.id} />
                  <select name="printer_id" class="min-w-0 flex-1 rounded-lg border border-slate-700 bg-slate-950 px-2 py-1 text-xs text-white">
                    <option :for={p <- @printers} value={p.id}><%= p.name %></option>
                  </select>
                  <button type="submit" class="rounded-lg bg-emerald-600 px-2.5 py-1 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer">
                    Print
                  </button>
                </form>

                <div class="flex items-center justify-between gap-2 text-xs">
                  <button
                    type="button"
                    phx-click="open_preview"
                    phx-value-id={gf.id}
                    class="rounded-lg bg-slate-800 px-2.5 py-1 text-slate-200 hover:bg-slate-700 cursor-pointer"
                  >
                    Preview
                  </button>
                  <div class="flex items-center gap-2">
                    <a
                      href={~p"/files/#{gf.id}/download"}
                      class="rounded-lg bg-slate-800 px-2.5 py-1 text-slate-200 hover:bg-slate-700"
                    >
                      Download
                    </a>
                    <button
                      type="button"
                      phx-click="delete_file"
                      phx-value-id={gf.id}
                      data-confirm={"Delete #{gf.filename}?"}
                      class="rounded-lg px-2 py-1 text-rose-400 hover:bg-rose-500/10 hover:text-rose-300 cursor-pointer"
                    >
                      Delete
                    </button>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>

      <%!-- On Printer Tab --%>
      <div :if={@tab == :printer} class="space-y-4">
        <div class="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
          <div class="flex flex-wrap items-center gap-3">
            <label class="text-xs font-medium text-slate-300">Printer Storage</label>
            <form :if={@printers != []} id="printer-files-select-form" phx-change="select_printer">
              <select name="printer_id" class="rounded-lg border border-slate-700 bg-slate-950 px-3 py-1.5 text-sm text-white">
                <option :for={p <- @printers} value={p.id} selected={p.id == @selected_printer_id}>
                  <%= p.name %> (<%= p.ip %>)
                </option>
              </select>
            </form>
          </div>
          <button
            type="button"
            phx-click="refresh_printer_files"
            class="rounded-lg bg-slate-800 px-3 py-1.5 text-xs font-medium text-slate-200 hover:bg-slate-700 cursor-pointer"
          >
            ↻ Refresh
          </button>
        </div>

        <div :if={@printer_files_error} class="rounded-xl border border-rose-500/30 bg-rose-950/30 px-4 py-3 text-xs text-rose-200">
          <%= @printer_files_error %>
        </div>

        <div :if={@printer_files_loading} class="rounded-2xl border border-slate-800 bg-slate-900/60 p-8 text-center text-sm text-slate-400">
          Loading files from printer internal storage…
        </div>

        <div
          :if={not @printer_files_loading and is_nil(@printer_files_error) and @printer_files == []}
          class="rounded-2xl border border-dashed border-slate-800 bg-slate-900/40 p-8 text-center text-sm text-slate-400"
        >
          No files found on printer storage.
        </div>

        <div :if={@printer_files != []} class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4">
          <div
            :for={pf <- @printer_files}
            class="group flex flex-col overflow-hidden rounded-2xl border border-slate-800 bg-slate-900/80"
          >
            <% p_thumb = GcodeMeta.thumbnail_data_uri(Map.get(@printer_thumbs, pf["filename"], "")) %>
            <button
              type="button"
              phx-click="open_printer_preview"
              phx-value-filename={pf["filename"]}
              class="relative h-36 w-full overflow-hidden border-b border-slate-800 bg-slate-950/90 flex items-center justify-center cursor-pointer"
            >
              <img :if={p_thumb != ""} src={p_thumb} alt={pf["filename"]} class="h-full w-full object-contain p-2 transition duration-200 group-hover:scale-105" />
              <div :if={p_thumb == ""} class="flex flex-col items-center gap-1 text-slate-500">
                <span class="text-2xl">🖨️</span>
                <span class="text-[11px]">
                  <%= if @thumb_inflight == pf["filename"], do: "Loading preview…", else: "No Preview" %>
                </span>
              </div>
            </button>

            <div class="flex flex-1 flex-col gap-2 p-4">
              <p class="truncate text-sm font-semibold text-white" title={pf["filename"]}><%= pf["filename"] %></p>
              <p class="text-xs text-slate-400">
                <%= format_bytes(pf["size"] || 0) %> · <%= format_timestamp(pf["timestamp"]) %>
              </p>
              <div class="mt-auto flex items-center justify-between pt-2 border-t border-slate-800/80 text-xs">
                <button
                  type="button"
                  phx-click="open_printer_preview"
                  phx-value-filename={pf["filename"]}
                  class="rounded-lg bg-slate-800 px-2.5 py-1 text-slate-200 hover:bg-slate-700 cursor-pointer"
                >
                  Preview
                </button>
                <button
                  type="button"
                  phx-click="delete_printer_file"
                  phx-value-filename={pf["filename"]}
                  data-confirm={"Delete #{pf["filename"]} from printer storage?"}
                  class="rounded-lg px-2 py-1 text-rose-400 hover:bg-rose-500/10 hover:text-rose-300 cursor-pointer"
                >
                  Delete
                </button>
              </div>
            </div>
          </div>
        </div>
      </div>

      <%!-- Recent Print Jobs --%>
      <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-5 space-y-3">
        <h2 class="text-base font-semibold text-white">Recent Print Jobs</h2>
        <p :if={@jobs == []} class="text-xs text-slate-400">No print jobs recorded yet.</p>
        <div :if={@jobs != []} class="overflow-x-auto">
          <table class="w-full text-left text-xs text-slate-300">
            <thead class="border-b border-slate-800 text-slate-400">
              <tr>
                <th class="py-2 pr-4">Preview</th>
                <th class="py-2 pr-4">Printer</th>
                <th class="py-2 pr-4">File</th>
                <th class="py-2 pr-4">Status</th>
                <th class="py-2 pr-4">Duration</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-slate-800/60">
              <tr :for={j <- @jobs}>
                <td class="py-2 pr-4">
                  <% job_thumb = GcodeMeta.thumbnail_data_uri(j.gcode_file && j.gcode_file.thumbnail_b64) %>
                  <div class="h-10 w-14 overflow-hidden rounded border border-slate-800 bg-slate-950 flex items-center justify-center">
                    <img :if={job_thumb != ""} src={job_thumb} alt={j.filename} class="h-full w-full object-contain" />
                    <span :if={job_thumb == ""} class="text-[10px] text-slate-600">—</span>
                  </div>
                </td>
                <td class="py-2 pr-4 font-medium text-white"><%= (j.printer && j.printer.name) || "##{j.printer_id}" %></td>
                <td class="py-2 pr-4"><%= j.filename %></td>
                <td class="py-2 pr-4"><%= j.status %></td>
                <td class="py-2 pr-4"><%= format_duration(j.duration_sec) %></td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>

      <%!-- Model Preview Modal --%>
      <div
        :if={@preview_file}
        id="model-preview-modal"
        class="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-sm"
      >
        <div class="w-full max-w-2xl rounded-2xl border border-slate-800 bg-slate-900 p-6 shadow-2xl space-y-4">
          <%= case @preview_file do %>
            <% {:library, gf} -> %>
              <% modal_thumb = GcodeMeta.thumbnail_data_uri(gf.thumbnail_b64) %>
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0">
                  <h2 class="truncate text-lg font-semibold text-white" title={gf.filename}><%= gf.filename %></h2>
                  <p class="font-mono text-[11px] text-slate-400">MD5: <%= gf.md5 %></p>
                </div>
                <button
                  type="button"
                  phx-click="close_preview"
                  class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
                >
                  ✕
                </button>
              </div>

              <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
                <div class="flex max-h-80 items-center justify-center overflow-hidden rounded-xl border border-slate-800 bg-slate-950 p-3">
                  <img :if={modal_thumb != ""} src={modal_thumb} alt={gf.filename} class="max-h-72 w-full object-contain" />
                  <span :if={modal_thumb == ""} class="py-12 text-xs text-slate-500">No embedded preview</span>
                </div>

                <div class="space-y-3 text-xs">
                  <div class="grid grid-cols-2 gap-2">
                    <div class="rounded-lg border border-slate-800 bg-slate-950/70 p-2.5">
                      <p class="text-slate-400">Est. Time</p>
                      <p class="mt-0.5 font-semibold text-white"><%= format_duration(gf.est_print_time_sec) %></p>
                    </div>
                    <div class="rounded-lg border border-slate-800 bg-slate-950/70 p-2.5">
                      <p class="text-slate-400">Size</p>
                      <p class="mt-0.5 font-semibold text-white"><%= format_bytes(gf.size_bytes) %></p>
                    </div>
                    <div class="rounded-lg border border-slate-800 bg-slate-950/70 p-2.5">
                      <p class="text-slate-400">Layers</p>
                      <p class="mt-0.5 font-semibold text-white"><%= gf.layer_count %></p>
                    </div>
                    <div class="rounded-lg border border-slate-800 bg-slate-950/70 p-2.5">
                      <p class="text-slate-400">Layer Height</p>
                      <p class="mt-0.5 font-semibold text-white">
                        <%= gf.layer_height %>mm
                        <%= if gf.first_layer_height > 0, do: "(1st #{gf.first_layer_height}mm)" %>
                      </p>
                    </div>
                  </div>

                  <div :if={gf.gcode_filaments != []} class="space-y-1.5">
                    <p class="font-medium text-slate-300">Filaments</p>
                    <div class="flex flex-wrap gap-1.5">
                      <span
                        :for={fil <- gf.gcode_filaments}
                        class="inline-flex items-center gap-1.5 rounded-lg border border-slate-800 bg-slate-950 px-2 py-1 text-slate-200"
                      >
                        <span class="h-3 w-3 rounded-full border border-white/20" style={"background-color: #{fil["color_hex"] || "#fff"}"}></span>
                        T<%= (fil["slot_index"] || 0) + 1 %> · <%= fil["material"] %>
                      </span>
                    </div>
                  </div>

                  <% svg_uri = GcodeMeta.svg_data_uri(gf.svg_image) %>
                  <div :if={svg_uri != ""} class="space-y-1.5">
                    <p class="font-medium text-slate-300">Build Plate Layout</p>
                    <img
                      src={svg_uri}
                      alt="Build plate layout"
                      class="h-28 w-full rounded-lg border border-slate-800 bg-slate-950 object-contain p-1"
                    />
                  </div>
                </div>
              </div>

              <div class="flex flex-wrap items-center justify-between gap-3 border-t border-slate-800 pt-4">
                <a
                  href={~p"/files/#{gf.id}/download"}
                  class="rounded-lg border border-slate-700 bg-slate-800 px-3.5 py-2 text-xs font-medium text-slate-200 hover:bg-slate-700"
                >
                  Download G-Code
                </a>

                <form :if={@printers != []} phx-submit="print_on" class="flex flex-1 items-center justify-end gap-2">
                  <input type="hidden" name="file_id" value={gf.id} />
                  <select name="printer_id" class="rounded-lg border border-slate-700 bg-slate-950 px-3 py-1.5 text-xs text-white">
                    <option :for={p <- @printers} value={p.id}><%= p.name %> (<%= p.ip %>)</option>
                  </select>
                  <button type="submit" class="rounded-lg bg-emerald-600 px-4 py-1.5 text-xs font-semibold text-white hover:bg-emerald-500 cursor-pointer">
                    Start Print
                  </button>
                </form>
              </div>

            <% {:printer, rec, thumb, _pid} -> %>
              <% p_modal_thumb = GcodeMeta.thumbnail_data_uri(thumb) %>
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0">
                  <h2 class="truncate text-lg font-semibold text-white" title={rec["filename"]}><%= rec["filename"] %></h2>
                  <p class="text-xs text-slate-400">
                    On printer storage · <%= format_bytes(rec["size"] || 0) %> · <%= format_timestamp(rec["timestamp"]) %>
                  </p>
                </div>
                <button
                  type="button"
                  phx-click="close_preview"
                  class="rounded-lg px-2 py-1 text-sm text-slate-400 hover:bg-slate-800 hover:text-white cursor-pointer"
                >
                  ✕
                </button>
              </div>

              <div class="flex max-h-96 items-center justify-center overflow-hidden rounded-xl border border-slate-800 bg-slate-950 p-4">
                <img :if={p_modal_thumb != ""} src={p_modal_thumb} alt={rec["filename"]} class="max-h-80 w-full object-contain" />
                <span :if={p_modal_thumb == ""} class="py-12 text-xs text-slate-500">No embedded preview returned by printer</span>
              </div>
          <% end %>
        </div>
      </div>

      <PrintDialog.print_dialog dialog={@print_dialog} printers={@printers} allow_printer_switch={true} />
    </div>
    """
  end
end

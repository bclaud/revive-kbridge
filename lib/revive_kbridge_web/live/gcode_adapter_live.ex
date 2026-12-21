defmodule ReviveKbridgeWeb.GcodeAdapterLive do
  use ReviveKbridgeWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-8">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div class="max-w-3xl space-y-2">
          <div class="inline-flex items-center gap-2 rounded-full border border-violet-500/30 bg-violet-500/10 px-3 py-1 text-xs font-medium text-violet-300">
            Bridge Compatibility Feature
          </div>
          <h1 class="text-2xl font-semibold tracking-tight text-white">Kobra G-Code Adapter</h1>
          <p class="text-sm leading-relaxed text-slate-300">
            Automatically rewrites stock OrcaSlicer Klipper-flavor motion and pressure-advance commands into the
            exact dialect emitted by <span class="font-medium text-white">Anycubic Slicer Next 2.0.0.7</span> for
            Kobra Firmware 2.0 (<span class="font-medium text-white">Kobra X</span> &amp;
            <span class="font-medium text-white">Kobra 4</span>) and GoKlipper / KobraOS printers.
          </p>
        </div>

        <.link
          navigate={~p"/files"}
          class="rounded-lg border border-slate-700 bg-slate-900 px-3.5 py-2 text-xs font-medium text-slate-200 transition hover:bg-slate-800 hover:text-white"
        >
          Back to G-Code Library
        </.link>
      </div>

      <%!-- Why this exists --%>
      <section class="rounded-2xl border border-slate-800 bg-slate-900/70 p-6 space-y-4">
        <h2 class="text-lg font-semibold text-white">Why this feature exists</h2>
        <div class="space-y-3 text-sm leading-relaxed text-slate-300">
          <p>
            Even though both OrcaSlicer and Anycubic Slicer Next mark Kobra profiles as
            <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-violet-300">; gcode_flavor = klipper</code>,
            stock OrcaSlicer emits Klipper extended commands for acceleration and Pressure Advance:
            <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-amber-300">SET_VELOCITY_LIMIT ACCEL=...</code>
            and
            <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-amber-300">SET_PRESSURE_ADVANCE ADVANCE=...</code>
            (often with no space before the trailing <code class="font-mono text-xs text-slate-200">;</code> comment).
          </p>
          <p>
            Comparing real sliced output from <span class="font-medium text-white">Anycubic Slicer Next 2.0.0.7</span>
            on both <span class="font-medium text-white">Anycubic Kobra X</span> and
            <span class="font-medium text-white">Anycubic Kobra 4</span> showed that Anycubic itself patches those two
            commands into Marlin-style <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-emerald-300">M204 S...</code>
            and <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-emerald-300">M900 K...</code>,
            while keeping <code class="rounded bg-slate-950 px-1.5 py-0.5 font-mono text-xs text-sky-300">SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=...</code>
            intact. Without adapting them, per-feature acceleration and Pressure Advance overrides can be silently ignored
            by Kobra firmware (and GoKlipper's whitespace-splitting parser can choke on inline comments with no leading space).
          </p>
        </div>
      </section>

      <%!-- Exact Command Rewrite Table --%>
      <section class="rounded-2xl border border-slate-800 bg-slate-900/70 p-6 space-y-4">
        <div class="space-y-1">
          <h2 class="text-lg font-semibold text-white">Exact Rewrite Rules</h2>
          <p class="text-xs text-slate-400">
            Unlike older community scripts that rewrite <code class="font-mono">SQUARE_CORNER_VELOCITY</code> to <code class="font-mono">M205</code> or misparse <code class="font-mono">VELOCITY=</code> as acceleration, Revive KBridge parses each key explicitly and mirrors Anycubic Slicer Next 2.0.0.7.
          </p>
        </div>

        <div class="overflow-x-auto rounded-xl border border-slate-800">
          <table class="min-w-full divide-y divide-slate-800 text-left text-xs">
            <thead class="bg-slate-950/80 text-slate-400">
              <tr>
                <th class="px-4 py-3 font-medium">Command Type</th>
                <th class="px-4 py-3 font-medium">Input (OrcaSlicer 2.5.3)</th>
                <th class="px-4 py-3 font-medium">Output (Revive KBridge)</th>
                <th class="px-4 py-3 font-medium">Action</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-slate-800/80 bg-slate-900/40 font-mono text-[11px]">
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Acceleration</td>
                <td class="px-4 py-3 text-amber-200">
                  SET_VELOCITY_LIMIT ACCEL=500 ACCEL_TO_DECEL=250 MINIMUM_CRUISE_RATIO=0.5
                </td>
                <td class="px-4 py-3 text-emerald-300">M204 S500</td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Rewritten</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Pressure Advance</td>
                <td class="px-4 py-3 text-amber-200">
                  SET_PRESSURE_ADVANCE ADVANCE=0.036; Override pressure advance value
                </td>
                <td class="px-4 py-3 text-emerald-300">
                  M900 K0.036 ; Override pressure advance value
                </td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Rewritten + space before ;</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Square Corner Velocity</td>
                <td class="px-4 py-3 text-sky-200">SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9</td>
                <td class="px-4 py-3 text-sky-200">SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9</td>
                <td class="px-4 py-3 font-sans text-xs text-sky-300">Kept unchanged</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Combined Accel + SCV</td>
                <td class="px-4 py-3 text-amber-200">
                  SET_VELOCITY_LIMIT ACCEL=500 SQUARE_CORNER_VELOCITY=9
                </td>
                <td class="px-4 py-3 text-emerald-300">
                  <div>M204 S500</div>
                  <div class="text-sky-200">SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=9</div>
                </td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Split into 2 lines</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Start signal (M75)</td>
                <td class="px-4 py-3 text-amber-200">T0</td>
                <td class="px-4 py-3 text-emerald-300">
                  <div>T0</div>
                  <div>M75 ; The first extruder is ready.</div>
                </td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Injected once when missing</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Layer-1 Object Skip Z-Sync</td>
                <td class="px-4 py-3 text-amber-200">EXCLUDE_OBJECT_START NAME=...</td>
                <td class="px-4 py-3 text-emerald-300">
                  <div>G1 Z0.200 ; for object exclusion</div>
                  <div>EXCLUDE_OBJECT_START NAME=...</div>
                </td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Once on Layer 1 only</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Header &amp; Footer Metadata</td>
                <td class="px-4 py-3 text-amber-200">
                  OrcaSlicer filament/flush/time comments
                </td>
                <td class="px-4 py-3 text-emerald-300">
                  ; exclude_object: 1, ; model_instances, ; paint_info, ; project_info (flush matrix), ; ams_info, ; statistics
                </td>
                <td class="px-4 py-3 font-sans text-xs text-emerald-300">Synthesized when missing</td>
              </tr>
              <tr>
                <td class="px-4 py-3 font-sans text-xs font-medium text-slate-200">Binary G-code (.bgcode)</td>
                <td class="px-4 py-3 text-slate-400">GCDE binary header / .bgcode</td>
                <td class="px-4 py-3 text-slate-400">(byte-for-byte untouched)</td>
                <td class="px-4 py-3 font-sans text-xs text-slate-400">Skipped</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <%!-- Why bridge-side + Safety Guarantees --%>
      <div class="grid grid-cols-1 gap-4 md:grid-cols-2">
        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-5 space-y-2">
          <h3 class="text-sm font-semibold text-white">No slicer plugins required</h3>
          <p class="text-xs leading-relaxed text-slate-300">
            Keep stock OrcaSlicer configured with <span class="font-mono text-slate-200">Host Type: Octo/Klipper</span>.
            No Python post-processing scripts or custom slicer forks needed — every upload sent to a printer with the
            toggle enabled is adapted automatically on the bridge.
          </p>
        </div>

        <div class="rounded-2xl border border-slate-800 bg-slate-900/70 p-5 space-y-2">
          <h3 class="text-sm font-semibold text-white">Safe &amp; MD5-consistent</h3>
          <p class="text-xs leading-relaxed text-slate-300">
            Adaptation runs <span class="font-medium text-white">before</span> metadata extraction, MD5 hashing, and
            disk storage so the stored file, byte size, MD5 sent in MQTT <code class="font-mono text-slate-200">start_print</code>,
            and bytes uploaded to the printer always match 100%. It is idempotent and skips fast on large 75–200 MB plates
            that do not contain Klipper motion commands.
          </p>
        </div>
      </div>

      <%!-- Per-Printer Status --%>
      <section class="rounded-2xl border border-slate-800 bg-slate-900/70 p-6 space-y-4">
        <div>
          <h2 class="text-lg font-semibold text-white">Per-Printer Status</h2>
          <p class="text-xs text-slate-400">
            Toggle <span class="font-medium text-slate-200">Adapt Kobra G-code</span> live inside any printer's Settings card.
          </p>
        </div>

        <div :if={@nav_printers == []} class="rounded-xl border border-dashed border-slate-800 bg-slate-950/40 p-6 text-center text-sm text-slate-400">
          No printers configured yet. Add one from the <.link navigate={~p"/"} class="text-violet-400 hover:underline">Fleet</.link> page.
        </div>

        <div :if={@nav_printers != []} class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
          <div
            :for={p <- @nav_printers}
            id={"adapter-printer-#{p.printer_id}"}
            class="flex items-center justify-between gap-3 rounded-xl border border-slate-800 bg-slate-950/60 p-4"
          >
            <% enabled? = Map.get(p.printer_config, :adapt_kobra_gcode, true) != false %>
            <div class="min-w-0">
              <div class="truncate text-sm font-semibold text-white"><%= p.name %></div>
              <div class="truncate text-xs text-slate-400"><%= p.model %></div>
            </div>
            <div class="flex shrink-0 items-center gap-2">
              <span class={"rounded-full border px-2.5 py-0.5 text-[11px] font-medium #{if enabled?, do: "border-emerald-500/40 bg-emerald-500/10 text-emerald-300", else: "border-slate-700 bg-slate-800 text-slate-300"}"}>
                <%= if enabled?, do: "Enabled", else: "Disabled" %>
              </span>
              <.link
                navigate={"/printers/#{p.printer_id}#printer-settings"}
                class="rounded-lg border border-slate-700 bg-slate-900 px-2.5 py-1 text-xs font-medium text-slate-200 transition hover:bg-slate-800 hover:text-white"
              >
                Configure
              </.link>
            </div>
          </div>
        </div>
      </section>
    </div>
    """
  end
end

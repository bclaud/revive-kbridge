defmodule ReviveKbridge.GcodeAdapter do
  @moduledoc """
  Adapts OrcaSlicer Klipper-flavor `.gcode` files to match the dialect and
  metadata emitted by Anycubic Slicer Next 2.0.0.7 for Kobra Firmware 2.0
  (Kobra X / Kobra 4) and GoKlipper / KobraOS:

    * `SET_PRESSURE_ADVANCE ADVANCE=<val>[;comment]` -> `M900 K<val>[ ;comment]`
    * `SET_VELOCITY_LIMIT ... ACCEL=<val> ...` -> `M204 S<val>` (preserving
      `SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=<scv>` on its own line if both
      appear together)
    * Standalone `SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=<val>` is kept
      unchanged (matching Anycubic Slicer Next 2.0.0.7 output).
    * For full sliced files (containing `; HEADER_BLOCK_END`), synthesizes
      missing Anycubic metadata (`; exclude_object: 1`, `; model_instances`,
      `; paint_info`, `; project_info` flush matrix, `; ams_info`,
      `; statistics`), injects `M75 ; The first extruder is ready.` after the
      initial `T<n>` tool select, and prepends `G1 Z<layer1> ; for object
      exclusion` before Layer 1's first `EXCLUDE_OBJECT_START` only.
    * Binary `.bgcode` files (`GCDE` magic header or `.bgcode` extension) are
      skipped untouched.
  """

  @pa_advance_re ~r/(?:^|\s)ADVANCE=([0-9]*\.?[0-9]+)/i
  @accel_re ~r/(?:^|\s)ACCEL=([0-9]+(?:\.[0-9]+)?)/i
  @scv_re ~r/(?:^|\s)SQUARE_CORNER_VELOCITY=([0-9]+(?:\.[0-9]+)?)/i
  @tool_select_re ~r/^T\d+(?:\s*(?:;.*)?)?$/

  @head_tail_limit 131_072
  @exec_scan_limit 262_144
  @obj_scan_limit 2_097_152

  @type stats :: %{
          adapted?: boolean(),
          accel_rewritten: non_neg_integer(),
          pa_rewritten: non_neg_integer(),
          metadata_injected?: boolean(),
          m75_injected?: boolean(),
          z_sync_injected?: boolean(),
          skipped_binary?: boolean()
        }

  @spec adapt(binary(), String.t() | nil) :: {binary(), stats()}
  def adapt(binary, filename \\ nil) when is_binary(binary) do
    cond do
      binary_bgcode?(binary, filename) ->
        {binary,
         %{
           adapted?: false,
           accel_rewritten: 0,
           pa_rewritten: 0,
           metadata_injected?: false,
           m75_injected?: false,
           z_sync_injected?: false,
           skipped_binary?: true
         }}

      true ->
        adapt_text(binary)
    end
  end

  defp adapt_text(binary) do
    size = byte_size(binary)
    head = binary_part(binary, 0, min(size, @head_tail_limit))
    has_header_end? = :binary.match(head, "; HEADER_BLOCK_END") != :nomatch

    if not has_header_end? and
         :binary.match(binary, ["SET_PRESSURE_ADVANCE", "SET_VELOCITY_LIMIT"]) == :nomatch do
      {binary, no_op_stats()}
    else
      plan = build_plan(binary, size, head, has_header_end?)
      has_motion_cmds? = :binary.match(binary, ["SET_PRESSURE_ADVANCE", "SET_VELOCITY_LIMIT"]) != :nomatch

      if plan.header_inject_lines == [] and plan.footer_inject_lines == [] and
           plan.m75_done? and plan.z_sync_done? and not has_motion_cmds? do
        {binary, no_op_stats()}
      else
        execute_pass(binary, plan)
      end
    end
  end

  defp no_op_stats do
    %{
      adapted?: false,
      accel_rewritten: 0,
      pa_rewritten: 0,
      metadata_injected?: false,
      m75_injected?: false,
      z_sync_injected?: false,
      skipped_binary?: false
    }
  end

  defp build_plan(_binary, _size, head, false) do
    %{
      has_header_end?: false,
      file_eol: detect_eol(head),
      header_inject_lines: [],
      footer_inject_lines: [],
      m75_done?: true,
      z_sync_done?: true
    }
  end

  defp build_plan(binary, size, head, true) do
    tail =
      if size > @head_tail_limit do
        binary_part(binary, size - @head_tail_limit, @head_tail_limit)
      else
        head
      end

    search =
      if size > @head_tail_limit do
        head <> "\n" <> tail
      else
        head
      end

    exec_slice = binary_part(binary, 0, min(size, @exec_scan_limit))
    obj_slice = binary_part(binary, 0, min(size, @obj_scan_limit))

    header_block =
      case :binary.split(head, "; HEADER_BLOCK_END") do
        [before, _] -> before
        [before] -> before
      end

    has_exclude_object_hdr? = Regex.match?(~r/^;\s*exclude_object\s*:/m, header_block)
    has_paint_info_hdr? = Regex.match?(~r/^;\s*paint_info\s*=/m, header_block)
    has_project_info_hdr? = Regex.match?(~r/^;\s*project_info\s*=/m, header_block)
    has_ams_info_footer? = :binary.match(tail, "; ams_info = begin") != :nomatch
    has_statistics_footer? = :binary.match(tail, "; statistics = begin") != :nomatch
    has_m75? = Regex.match?(~r/^[ \t]*M75\b/m, exec_slice)
    has_z_exclusion? = :binary.match(exec_slice, "; for object exclusion") != :nomatch

    object_count = Regex.scan(~r/^EXCLUDE_OBJECT_DEFINE\s+NAME=/m, obj_slice) |> length()

    colors = parse_colors(search)
    materials = parse_materials(search)

    paint_info_json =
      if not has_paint_info_hdr? or not has_ams_info_footer? do
        build_paint_info_json(head, search, colors, materials)
      else
        nil
      end

    project_info_json =
      if not has_project_info_hdr? do
        build_project_info_json(search, colors, materials)
      else
        nil
      end

    header_inject_lines =
      []
      |> maybe_append(
        object_count > 0 and not has_exclude_object_hdr?,
        ["; exclude_object: 1", "; model_instances: #{object_count}"]
      )
      |> maybe_append(
        paint_info_json != nil and not has_paint_info_hdr?,
        ["; paint_info = #{paint_info_json}"]
      )
      |> maybe_append(
        project_info_json != nil and not has_project_info_hdr?,
        ["; project_info = #{project_info_json}", "; flush_multiplier_calculate_by_acnext: 1"]
      )

    stat_lines =
      if not has_statistics_footer? do
        build_statistics_lines(search)
      else
        []
      end

    footer_inject_lines =
      []
      |> maybe_append(
        paint_info_json != nil and not has_ams_info_footer?,
        ["", "; ams_info = begin", "; paint_info = #{paint_info_json}", "; ams_info = end"]
      )
      |> maybe_append(
        stat_lines != [],
        ["", "; statistics = begin"] ++ stat_lines ++ ["; statistics = end"]
      )

    %{
      has_header_end?: true,
      file_eol: detect_eol(head),
      header_inject_lines: header_inject_lines,
      footer_inject_lines: footer_inject_lines,
      m75_done?: has_m75?,
      z_sync_done?: has_z_exclusion?
    }
  end

  defp detect_eol(sample) do
    if :binary.match(sample, "\r\n") != :nomatch, do: "\r", else: ""
  end

  defp maybe_append(acc, true, items), do: acc ++ items
  defp maybe_append(acc, false, _items), do: acc

  defp parse_colors(search) do
    match =
      Regex.run(~r/^;\s*filament_colour\s*=\s*([^\r\n]+)/m, search) ||
        Regex.run(~r/^;\s*filament_multi_colour\s*=\s*([^\r\n]+)/m, search)

    case match do
      [_, raw] ->
        raw
        |> String.split(";")
        |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#")))
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  defp parse_materials(search) do
    case Regex.run(~r/^;\s*filament_type\s*=\s*([^\r\n]+)/m, search) do
      [_, raw] ->
        raw
        |> String.split(~r/[;,]/)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  defp build_paint_info_json(head, search, colors, materials) do
    used_indices = detect_used_indices(head, search, colors, materials)

    if used_indices == [] do
      nil
    else
      entries =
        Enum.map(used_indices, fn idx ->
          hex = Enum.at(colors, idx, "FFFFFF")
          mat = Enum.at(materials, idx, "PLA")

          %{
            "material_type" => mat,
            "paint_color" => hex_to_rgb(hex),
            "paint_index" => idx
          }
        end)

      Jason.encode!(entries)
    end
  end

  defp detect_used_indices(head, search, colors, materials) do
    header_indices =
      case Regex.run(~r/^;\s*filament\s*:\s*([^\r\n]+)/m, head) do
        [_, raw] ->
          raw
          |> String.split(",")
          |> Enum.flat_map(fn item ->
            case Integer.parse(String.trim(item)) do
              {n, _} when n > 0 -> [n - 1]
              _ -> []
            end
          end)
          |> Enum.uniq()
          |> Enum.sort()

        _ ->
          []
      end

    cond do
      header_indices != [] ->
        header_indices

      true ->
        mm_indices =
          case Regex.run(~r/^;\s*filament used \[mm\]\s*=\s*([^\r\n]+)/m, search) do
            [_, raw] ->
              raw
              |> String.split(",")
              |> Enum.with_index()
              |> Enum.flat_map(fn {item, idx} ->
                case Float.parse(String.trim(item)) do
                  {v, _} when v > 0.0 -> [idx]
                  _ -> []
                end
              end)

            _ ->
              []
          end

        cond do
          mm_indices != [] -> mm_indices
          colors != [] or materials != [] -> [0]
          true -> []
        end
    end
  end

  defp hex_to_rgb(hex) when is_binary(hex) do
    clean = hex |> String.trim() |> String.trim_leading("#") |> String.upcase()

    with <<r::binary-size(2), g::binary-size(2), b::binary-size(2)>> <- clean,
         {rv, ""} <- Integer.parse(r, 16),
         {gv, ""} <- Integer.parse(g, 16),
         {bv, ""} <- Integer.parse(b, 16) do
      [rv, gv, bv]
    else
      _ -> [255, 255, 255]
    end
  end

  defp build_project_info_json(search, colors, materials) do
    matrix = parse_float_list(search, ~r/^;\s*flush_volumes_matrix\s*=\s*([^\r\n]+)/m)

    if matrix == [] do
      nil
    else
      vector = parse_float_list(search, ~r/^;\s*flush_volumes_vector\s*=\s*([^\r\n]+)/m)

      mult =
        case Regex.run(~r/^;\s*flush_multiplier\s*=\s*([0-9.]+)/m, search) do
          [_, raw] -> parse_float_or(raw, 1.0)
          _ -> 1.0
        end

      chan_mults =
        case parse_float_list(search, ~r/^;\s*flush_volumes_chan_multipliers\s*=\s*([^\r\n]+)/m) do
          [] -> List.duplicate(1.0, max(4, max(length(colors), length(materials))))
          list -> list
        end

      Jason.encode!(%{
        "flush_multiplier" => mult,
        "flush_volumes_chan_multipliers" => chan_mults,
        "flush_volumes_matrix" => matrix,
        "flush_volumes_vector" => vector
      })
    end
  end

  defp parse_float_list(search, regex) do
    case Regex.run(regex, search) do
      [_, raw] ->
        raw
        |> String.split(",")
        |> Enum.flat_map(fn item ->
          case Float.parse(String.trim(item)) do
            {v, _} -> [v]
            :error -> []
          end
        end)

      _ ->
        []
    end
  end

  defp parse_float_or(raw, default) do
    case Float.parse(String.trim(raw)) do
      {v, _} -> v
      :error -> default
    end
  end

  defp build_statistics_lines(search) do
    used_mm =
      search
      |> parse_float_list(~r/^;\s*filament used \[mm\]\s*=\s*([^\r\n]+)/m)
      |> Enum.sum()

    print_time =
      case Regex.run(~r/^;\s*estimated printing time \(normal mode\)\s*=\s*([^\r\n]+)/m, search) ||
             Regex.run(~r/^;\s*total estimated time:\s*([^\r\n]+)/m, search) do
        [_, val] -> String.trim(val)
        _ -> nil
      end

    total_layers =
      case Regex.run(~r/^;\s*total layer number:\s*(\d+)/m, search) ||
             Regex.run(~r/^;\s*total layers count\s*=\s*(\d+)/m, search) ||
             Regex.run(~r/^;\s*total_layers\s*=\s*(\d+)/m, search) do
        [_, val] -> val
        _ -> nil
      end

    []
    |> maybe_append(
      used_mm > 0.0,
      ["; used_filament = #{:erlang.float_to_binary(used_mm / 1000.0, decimals: 2)}"]
    )
    |> maybe_append(
      is_binary(print_time) and print_time != "",
      ["; print_time = #{print_time}"]
    )
    |> maybe_append(
      is_binary(total_layers) and total_layers != "",
      ["; total_layers = #{total_layers}"]
    )
  end

  defp binary_bgcode?(<<"GCDE", _::binary>>, _filename), do: true

  defp binary_bgcode?(_binary, filename) when is_binary(filename) do
    String.ends_with?(String.downcase(filename), ".bgcode")
  end

  defp binary_bgcode?(_binary, _filename), do: false

  defp execute_pass(binary, plan) do
    lines = :binary.split(binary, "\n", [:global])

    init_state = %{
      header_inject_lines: plan.header_inject_lines,
      header_injected?: false,
      in_exec?: false,
      m75_done?: plan.m75_done?,
      m75_injected?: false,
      z_sync_done?: plan.z_sync_done?,
      z_sync_injected?: false,
      first_layer_z: nil,
      accel_count: 0,
      pa_count: 0
    }

    {rev_lines, state} = do_pass(lines, [], init_state)

    {rev_lines, footer_injected?} =
      if plan.footer_inject_lines != [] do
        eol = plan.file_eol
        footer_lines = Enum.map(plan.footer_inject_lines, fn l -> [l, eol] end)
        base = trim_trailing_empty_lines(rev_lines)
        {Enum.reverse(footer_lines) ++ base, true}
      else
        {rev_lines, false}
      end

    metadata_injected? = state.header_injected? or footer_injected?

    if state.accel_count == 0 and state.pa_count == 0 and
         not metadata_injected? and not state.m75_injected? and not state.z_sync_injected? do
      {binary, no_op_stats()}
    else
      adapted =
        rev_lines
        |> Enum.reverse()
        |> Enum.intersperse("\n")
        |> IO.iodata_to_binary()

      {adapted,
       %{
         adapted?: true,
         accel_rewritten: state.accel_count,
         pa_rewritten: state.pa_count,
         metadata_injected?: metadata_injected?,
         m75_injected?: state.m75_injected?,
         z_sync_injected?: state.z_sync_injected?,
         skipped_binary?: false
       }}
    end
  end

  defp trim_trailing_empty_lines(["" | rest]), do: trim_trailing_empty_lines(rest)
  defp trim_trailing_empty_lines(["\r" | rest]), do: trim_trailing_empty_lines(rest)
  defp trim_trailing_empty_lines(lines), do: lines

  defp do_pass([], acc, state), do: {acc, state}

  defp do_pass([line | rest], acc, state) do
    {content, eol} = split_cr(line)
    {indent, trimmed} = split_leading_ws(content)

    cond do
      not state.header_injected? and state.header_inject_lines != [] and
          trimmed == "; HEADER_BLOCK_END" ->
        injected = Enum.map(state.header_inject_lines, fn l -> [l, eol] end)
        next_acc = [line | Enum.reverse(injected) ++ acc]
        do_pass(rest, next_acc, %{state | header_injected?: true})

      trimmed == "; EXECUTABLE_BLOCK_START" ->
        do_pass(rest, [line | acc], %{state | in_exec?: true})

      trimmed == "; EXECUTABLE_BLOCK_END" ->
        do_pass(rest, [line | acc], %{state | in_exec?: false})

      state.in_exec? and not state.z_sync_done? and state.first_layer_z == nil and
          match?(<<";Z:", _::binary>>, trimmed) ->
        <<";Z:", raw_z::binary>> = trimmed
        first_z = parse_first_layer_z(raw_z)
        do_pass(rest, [line | acc], %{state | first_layer_z: first_z})

      state.in_exec? and not state.m75_done? and Regex.match?(@tool_select_re, trimmed) ->
        m75_line = [indent, "M75 ; The first extruder is ready.", eol]
        do_pass(rest, [m75_line, line | acc], %{state | m75_done?: true, m75_injected?: true})

      state.in_exec? and not state.z_sync_done? and state.first_layer_z != nil and
          String.starts_with?(trimmed, "EXCLUDE_OBJECT_START ") ->
        z_line = [indent, "G1 Z", state.first_layer_z, " ; for object exclusion", eol]
        do_pass(rest, [line, z_line | acc], %{state | z_sync_done?: true, z_sync_injected?: true})

      true ->
        case adapt_motion_line(indent, trimmed, eol, line) do
          {:unchanged, _} ->
            do_pass(rest, [line | acc], state)

          {:pa, new_line} ->
            do_pass(rest, [new_line | acc], %{state | pa_count: state.pa_count + 1})

          {:accel, new_line} ->
            do_pass(rest, [new_line | acc], %{state | accel_count: state.accel_count + 1})
        end
    end
  end

  defp parse_first_layer_z(raw_z) do
    case Float.parse(String.trim(raw_z)) do
      {z, _} -> :erlang.float_to_binary(z, decimals: 3)
      :error -> nil
    end
  end

  defp adapt_motion_line(indent, trimmed, eol, line) do
    case trimmed do
      <<"SET_PRESSURE_ADVANCE", ws, _::binary>> when ws in [?\s, ?\t] ->
        adapt_pressure_advance(indent, trimmed, eol, line)

      <<"SET_VELOCITY_LIMIT", ws, _::binary>> when ws in [?\s, ?\t] ->
        adapt_velocity_limit(indent, trimmed, eol, line)

      _ ->
        {:unchanged, line}
    end
  end

  defp adapt_pressure_advance(indent, trimmed, eol, orig_line) do
    {cmd, comment_suffix} = split_comment(trimmed)

    case Regex.run(@pa_advance_re, cmd) do
      [_, val] ->
        {:pa, [indent, "M900 K", val, comment_suffix, eol]}

      _ ->
        {:unchanged, orig_line}
    end
  end

  defp adapt_velocity_limit(indent, trimmed, eol, orig_line) do
    {cmd, comment_suffix} = split_comment(trimmed)

    case Regex.run(@accel_re, cmd) do
      [_, raw_accel] ->
        accel = format_accel(raw_accel)

        case Regex.run(@scv_re, cmd) do
          [_, scv] ->
            {:accel,
             [
               indent,
               "M204 S",
               accel,
               comment_suffix,
               eol,
               "\n",
               indent,
               "SET_VELOCITY_LIMIT SQUARE_CORNER_VELOCITY=",
               scv,
               eol
             ]}

          _ ->
            {:accel, [indent, "M204 S", accel, comment_suffix, eol]}
        end

      _ ->
        {:unchanged, orig_line}
    end
  end

  defp format_accel(raw) do
    case Float.parse(raw) do
      {num, ""} ->
        truncated = trunc(num)

        if num == truncated * 1.0 do
          Integer.to_string(truncated)
        else
          raw
        end

      _ ->
        raw
    end
  end

  defp split_comment(str) do
    case :binary.split(str, ";") do
      [cmd] -> {cmd, ""}
      [cmd, comment] -> {cmd, [" ;", comment]}
    end
  end

  defp split_cr(line) do
    size = byte_size(line)

    if size > 0 and :binary.at(line, size - 1) == ?\r do
      {binary_part(line, 0, size - 1), "\r"}
    else
      {line, ""}
    end
  end

  defp split_leading_ws(line) do
    count = leading_ws_len(line, 0, byte_size(line))

    if count == 0 do
      {"", line}
    else
      {binary_part(line, 0, count), binary_part(line, count, byte_size(line) - count)}
    end
  end

  defp leading_ws_len(_line, idx, len) when idx >= len, do: idx

  defp leading_ws_len(line, idx, len) do
    case :binary.at(line, idx) do
      c when c in [?\s, ?\t] -> leading_ws_len(line, idx + 1, len)
      _ -> idx
    end
  end
end

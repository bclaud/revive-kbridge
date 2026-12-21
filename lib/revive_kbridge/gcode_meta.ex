defmodule ReviveKbridge.GcodeMeta do
  @moduledoc """
  Extracts metadata from OrcaSlicer / PrusaSlicer G-code binaries:
  MD5, estimated print time, layer heights, layer count, embedded PNG thumbnail,
  filament colors/materials/usage, and EXCLUDE_OBJECT_DEFINE part names.
  """

  def parse(data) when is_binary(data) do
    md5 = :crypto.hash(:md5, data) |> Base.encode16(case: :lower)
    {head, tail} = slice_head_tail(data, 131_072)
    search = head <> "\n" <> tail

    {layer_height, first_layer_height} = parse_layer_heights(search)
    thumbnail_b64 = extract_thumbnail(data)

    warnings =
      []
      |> maybe_warn(thumbnail_b64 == "", "Missing embedded PNG thumbnail")
      |> maybe_warn(layer_height == 0.0, "Missing slicer config block (layer_height)")

    %{
      md5: md5,
      est_print_time_sec: parse_estimated_time(search),
      layer_height: layer_height,
      first_layer_height: first_layer_height,
      layer_count: parse_layer_count(search),
      filament_used_mm: parse_filament_used_mm(search),
      thumbnail_b64: thumbnail_b64,
      gcode_filaments: extract_filament_info(data, search),
      objects_skip_parts: extract_exclude_objects(data),
      warnings: warnings
    }
  end

  defp maybe_warn(list, true, msg), do: list ++ [msg]
  defp maybe_warn(list, false, _msg), do: list

  defp slice_head_tail(data, limit) do
    size = byte_size(data)
    head = binary_part(data, 0, min(size, limit))

    tail =
      if size > limit do
        binary_part(data, max(0, size - limit), min(size, limit))
      else
        ""
      end

    {head, tail}
  end

  defp parse_estimated_time(search) do
    match =
      Regex.run(~r/;\s*total estimated time:\s*(.+)/, search) ||
        Regex.run(~r/;\s*estimated printing time \(normal mode\)\s*=\s*(.+)/, search)

    case match do
      [_, expr] ->
        Regex.scan(~r/(\d+)\s*([hms])/, expr)
        |> Enum.reduce(0, fn [_, val, unit], acc ->
          n = String.to_integer(val)

          case unit do
            "h" -> acc + n * 3600
            "m" -> acc + n * 60
            "s" -> acc + n
            _ -> acc
          end
        end)

      _ ->
        0
    end
  end

  defp parse_layer_heights(search) do
    layer_h = grab_float(search, ~r/;\s*layer_height\s*=\s*([0-9.]+)/)

    first_h =
      grab_float(search, ~r/;\s*initial_layer_print_height\s*=\s*([0-9.]+)/) ||
        grab_float(search, ~r/;\s*first_layer_height\s*=\s*([0-9.]+)/) ||
        layer_h

    {layer_h || 0.0, first_h || 0.0}
  end

  defp parse_layer_count(search) do
    case Regex.run(~r/;\s*total layer number:\s*(\d+)/, search) ||
           Regex.run(~r/;\s*total_layers\s*=\s*(\d+)/, search) do
      [_, n] -> String.to_integer(n)
      _ -> 0
    end
  end

  defp parse_filament_used_mm(search) do
    case Regex.run(~r/;\s*filament used \[mm\]\s*=\s*([0-9.,\s]+)/, search) do
      [_, raw] ->
        raw
        |> String.split(~r/[;,]/)
        |> Enum.map(fn s ->
          case Float.parse(String.trim(s)) do
            {v, _} -> v
            :error -> 0.0
          end
        end)
        |> Enum.sum()

      _ ->
        0.0
    end
  end

  defp grab_float(text, regex) do
    case Regex.run(regex, text) do
      [_, raw] ->
        case Float.parse(raw) do
          {v, _} -> v
          :error -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Returns a browser-ready `data:` URI for a Base64-encoded PNG or JPEG thumbnail.
  """
  def thumbnail_data_uri(nil), do: ""
  def thumbnail_data_uri(""), do: ""

  def thumbnail_data_uri(b64) when is_binary(b64) do
    if String.starts_with?(b64, "/9j/") do
      "data:image/jpeg;base64,#{b64}"
    else
      "data:image/png;base64,#{b64}"
    end
  end

  @doc """
  Returns a browser-ready `data:image/svg+xml;base64,...` URI for either raw SVG
  XML or an already Base64-encoded SVG payload (as returned by Anycubic `fileDetails`).
  """
  def svg_data_uri(nil), do: ""
  def svg_data_uri(""), do: ""

  def svg_data_uri(svg) when is_binary(svg) do
    trimmed = String.trim(svg)

    cond do
      trimmed == "" -> ""
      String.starts_with?(trimmed, "<") -> "data:image/svg+xml;base64,#{Base.encode64(trimmed)}"
      true -> "data:image/svg+xml;base64,#{trimmed}"
    end
  end

  defp extract_thumbnail(<<"GCDE", _version::32-little, checksum_type::16-little, rest::binary>>) do
    extract_bgcode_thumbnails(rest, checksum_type, [])
    |> Enum.max_by(&byte_size/1, fn -> <<>> end)
    |> case do
      <<>> -> ""
      raw -> Base.encode64(raw)
    end
  end

  defp extract_thumbnail(data) when is_binary(data) do
    scan_slice = header_slice(data, 2_097_152)

    thumbs =
      Regex.scan(
        ~r/;\s*thumbnail(?:_(?:PNG|JPG))?\s+begin\b([^\n]*)\r?\n(.*?);\s*thumbnail(?:_(?:PNG|JPG))?\s+end\b/s,
        scan_slice
      )
      |> Enum.map(fn [_, meta, block] ->
        b64 =
          block
          |> String.split(~r/\r?\n/)
          |> Enum.map(fn line ->
            line
            |> String.trim()
            |> String.trim_leading(";")
            |> String.trim()
          end)
          |> Enum.join()

        top? = Regex.match?(~r/\btop\b/i, meta)
        {top?, b64}
      end)
      |> Enum.reject(fn {_top?, b64} -> b64 == "" end)

    candidates =
      case Enum.reject(thumbs, fn {top?, _} -> top? end) do
        [] -> thumbs
        preview_thumbs -> preview_thumbs
      end

    candidates
    |> Enum.map(fn {_top?, b64} -> b64 end)
    |> Enum.max_by(&byte_size/1, fn -> "" end)
  end

  defp extract_bgcode_thumbnails(
         <<type::16-little, compression::16-little, uncomp_size::32-little, rest::binary>>,
         checksum_type,
         acc
       ) do
    param_len = if type == 5, do: 6, else: 2
    chk_len = if checksum_type == 1, do: 4, else: 0

    with {payload_size, after_size} when byte_size(after_size) >= param_len + payload_size + chk_len <-
           (case compression do
              0 -> {uncomp_size, rest}
              _ ->
                case rest do
                  <<comp_size::32-little, r::binary>> -> {comp_size, r}
                  _ -> :error
                end
            end),
         <<params::binary-size(param_len), payload::binary-size(payload_size), _chk::binary-size(chk_len),
           next::binary>> <- after_size do
      next_acc =
        case {type, compression, params} do
          {5, 0, <<format::16-little, _w::16-little, _h::16-little>>} when format in [0, 1] ->
            [payload | acc]

          _ ->
            acc
        end

      extract_bgcode_thumbnails(next, checksum_type, next_acc)
    else
      _ -> acc
    end
  end

  defp extract_bgcode_thumbnails(_rest, _checksum_type, acc), do: acc

  defp extract_filament_info(data, header) do
    parsed =
      header
      |> String.split("\n")
      |> Enum.reduce(%{colors: [], materials: [], hint: 0, order: []}, fn line, acc ->
        cond do
          Regex.match?(~r/^\s*;\s*filament_colour\s*=/, line) ->
            colors =
              line
              |> String.split("=", parts: 2)
              |> List.last()
              |> String.split(";")
              |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#")))
              |> Enum.reject(&(&1 == ""))

            %{acc | colors: colors}

          Regex.match?(~r/^\s*;\s*filament_multi_colour\s*=/, line) and acc.colors == [] ->
            colors =
              line
              |> String.split("=", parts: 2)
              |> List.last()
              |> String.split(";")
              |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#")))
              |> Enum.reject(&(&1 == ""))

            %{acc | colors: colors}

          Regex.match?(~r/^\s*;\s*filament_type\s*=/, line) ->
            mats =
              line
              |> String.split("=", parts: 2)
              |> List.last()
              |> String.split(~r/[;,]/)
              |> Enum.map(&String.trim/1)
              |> Enum.reject(&(&1 == ""))

            %{acc | materials: mats, hint: max(acc.hint, length(mats))}

          Regex.match?(~r/^\s*;\s*filament\s*:/, line) ->
            order =
              line
              |> String.split(":", parts: 2)
              |> List.last()
              |> String.split(",")
              |> Enum.flat_map(fn item ->
                case Integer.parse(String.trim(item)) do
                  {n, _} -> [n]
                  :error -> []
                end
              end)

            if order != [], do: %{acc | order: order}, else: acc

          true ->
            acc
        end
      end)

    max_order = if parsed.order != [], do: Enum.max(parsed.order), else: 0
    total = Enum.max([length(parsed.colors), length(parsed.materials), parsed.hint, max_order])

    if total <= 0 do
      []
    else
      used_body =
        if total > 1 do
          Regex.scan(~r/^[ \t]*T(\d+)\b/m, data)
          |> Enum.map(fn [_, n] -> String.to_integer(n) end)
          |> MapSet.new()
        else
          MapSet.new()
        end

      used_header =
        parsed.order
        |> Enum.map(&max(0, &1 - 1))
        |> MapSet.new()

      for i <- 0..(total - 1) do
        hex = Enum.at(parsed.colors, i, "FFFFFF")
        mat = Enum.at(parsed.materials, i, "PLA")

        is_used =
          cond do
            MapSet.size(used_body) > 0 -> MapSet.member?(used_body, i)
            MapSet.size(used_header) > 0 -> MapSet.member?(used_header, i)
            true -> true
          end

        %{
          "slot_index" => i,
          "color_hex" => "#" <> String.upcase(if(hex == "", do: "FFFFFF", else: hex)),
          "material" => mat,
          "is_used" => is_used
        }
      end
    end
  end

  defp extract_exclude_objects(data) do
    scan_slice = header_slice(data, 2_097_152)

    Regex.scan(~r/^EXCLUDE_OBJECT_DEFINE\s+NAME=([^\s]+)/m, scan_slice)
    |> Enum.map(fn [_, name] -> String.trim(name) end)
    |> Enum.uniq()
  end

  defp header_slice(data, limit) when byte_size(data) > limit, do: binary_part(data, 0, limit)
  defp header_slice(data, _limit), do: data
end

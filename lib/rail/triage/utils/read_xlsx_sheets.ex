defmodule Rail.Triage.Utils.ReadXlsxSheets do
  @moduledoc false

  @most_unzipped 50_000_000
  @date_formats Enum.to_list(14..17)
  @time_formats [18, 19, 20, 21, 45, 46, 47]
  @datetime_formats [22]

  @doc """
  Reads `body`, an .xlsx workbook, as `{:ok, [{sheet_name, csv}]}`, every sheet in the workbook's order with its
  values as Excel shows them, dates as ISO 8601. Returns `{:error, :unreadable}` for anything else, a workbook
  that unzips past #{div(@most_unzipped, 1_000_000)} MB, or one whose XML declares a DOCTYPE.
  """
  def read_xlsx_sheets(body) when is_binary(body) do
    with {:ok, [_comment | entries]} <- :zip.list_dir(body),
         true <- Enum.sum_by(entries, &unzipped_size/1) <= @most_unzipped,
         {:ok, unzipped} <- :zip.unzip(body, [:memory]),
         parts = Map.new(unzipped, fn {name, content} -> {to_string(name), content} end),
         {:ok, {sheets, date1904?}} <- workbook(parts),
         {:ok, targets} <- parse(parts["xl/_rels/workbook.xml.rels"], %{}, &relationship/2),
         {:ok, shared} <- shared_strings(parts["xl/sharedStrings.xml"]),
         {:ok, styles} <- styles(parts["xl/styles.xml"]) do
      read_sheets(sheets, parts, targets, %{shared: shared, styles: styles, date1904?: date1904?})
    else
      _unreadable -> {:error, :unreadable}
    end
  end

  defp read_sheets(sheets, parts, targets, context) do
    sheets
    |> Enum.reduce_while([], fn {name, id}, read ->
      case sheet(parts[part_path(targets[id])], context) do
        {:ok, rows} -> {:cont, [{name, csv(rows)} | read]}
        {:error, :unreadable} -> {:halt, :unreadable}
      end
    end)
    |> sheets_read()
  end

  defp sheets_read(:unreadable), do: {:error, :unreadable}
  defp sheets_read(read), do: {:ok, Enum.reverse(read)}

  defp unzipped_size({:zip_file, _name, info, _comment, _offset, _compressed}), do: elem(info, 1)

  defp part_path("/" <> path), do: path
  defp part_path(target) when is_binary(target), do: "xl/" <> target
  defp part_path(nil), do: nil

  defp workbook(parts) do
    with {:ok, %{sheets: sheets, date1904?: date1904?}} <-
           parse(parts["xl/workbook.xml"], %{sheets: [], date1904?: false}, &workbook_event/2) do
      {:ok, {Enum.reverse(sheets), date1904?}}
    end
  end

  defp workbook_event({:start, "sheet", attrs}, acc), do: %{acc | sheets: [{attrs["name"], attrs["id"]} | acc.sheets]}

  defp workbook_event({:start, "workbookPr", attrs}, acc), do: %{acc | date1904?: attrs["date1904"] in ["1", "true"]}

  defp workbook_event(_event, acc), do: acc

  defp relationship({:start, "Relationship", attrs}, acc), do: Map.put(acc, attrs["Id"], attrs["Target"])
  defp relationship(_event, acc), do: acc

  defp shared_strings(nil), do: {:ok, {}}

  defp shared_strings(xml) do
    with {:ok, %{strings: strings}} <-
           parse(xml, %{strings: [], text: nil, in_t: false, in_phonetic: false}, &shared_event/2) do
      tuple = strings |> Enum.reverse() |> List.to_tuple()
      {:ok, tuple}
    end
  end

  defp shared_event({:start, "si", _attrs}, acc), do: %{acc | text: []}
  defp shared_event({:start, "rPh", _attrs}, acc), do: %{acc | in_phonetic: true}
  defp shared_event({:end, "rPh"}, acc), do: %{acc | in_phonetic: false}
  defp shared_event({:start, "t", _attrs}, %{in_phonetic: false} = acc), do: %{acc | in_t: true}
  defp shared_event({:end, "t"}, acc), do: %{acc | in_t: false}
  defp shared_event({:text, text}, %{in_t: true} = acc), do: %{acc | text: [acc.text | text]}

  defp shared_event({:end, "si"}, acc), do: %{acc | strings: [IO.iodata_to_binary(acc.text) | acc.strings], text: nil}

  defp shared_event(_event, acc), do: acc

  defp styles(nil), do: {:ok, %{}}

  defp styles(xml) do
    with {:ok, %{formats: formats, xfs: xfs}} <-
           parse(xml, %{formats: %{}, xfs: [], in_cell_xfs: false}, &style_event/2) do
      kinds =
        xfs
        |> Enum.reverse()
        |> Enum.with_index()
        |> Enum.flat_map(fn {format_id, index} ->
          case format_kind(format_id, formats) do
            kind when kind in [:date, :time, :datetime] -> [{Integer.to_string(index), kind}]
            nil -> []
          end
        end)

      {:ok, Map.new(kinds)}
    end
  end

  defp style_event({:start, "numFmt", attrs}, acc),
    do: %{acc | formats: Map.put(acc.formats, attrs["numFmtId"], attrs["formatCode"])}

  defp style_event({:start, "cellXfs", _attrs}, acc), do: %{acc | in_cell_xfs: true}
  defp style_event({:end, "cellXfs"}, acc), do: %{acc | in_cell_xfs: false}
  defp style_event({:start, "xf", attrs}, %{in_cell_xfs: true} = acc), do: %{acc | xfs: [attrs["numFmtId"] | acc.xfs]}
  defp style_event(_event, acc), do: acc

  defp format_kind(format_id, formats) do
    case Integer.parse(format_id || "") do
      {id, ""} when id in @date_formats -> :date
      {id, ""} when id in @time_formats -> :time
      {id, ""} when id in @datetime_formats -> :datetime
      _custom -> custom_format_kind(formats[format_id])
    end
  end

  defp custom_format_kind(nil), do: nil

  defp custom_format_kind(code) do
    bare =
      code
      |> String.replace(~r/"[^"]*"|\[(?![hms]+\])[^\]]*\]|\\./i, "")
      |> String.split(";")
      |> List.first()
      |> String.downcase()

    case {String.contains?(bare, ["d", "y"]), String.contains?(bare, ["h", "s"])} do
      {true, true} -> :datetime
      {true, false} -> :date
      {false, true} -> :time
      {false, false} -> if String.contains?(bare, "m") and not String.contains?(bare, ["0", "#"]), do: :date
    end
  end

  defp sheet(nil, _context), do: {:ok, []}

  defp sheet(xml, context) do
    start = %{rows: [], row: nil, cell: nil, text: nil, in_value: false, in_phonetic: false, context: context}

    with {:ok, %{rows: rows}} <- parse(xml, start, &sheet_event/2), do: {:ok, Enum.reverse(rows)}
  end

  defp sheet_event({:start, "row", _attrs}, acc), do: %{acc | row: %{}}

  defp sheet_event({:end, "row"}, %{row: row} = acc) when map_size(row) == 0, do: %{acc | row: nil}

  defp sheet_event({:end, "row"}, %{row: row} = acc) do
    last = row |> Map.keys() |> Enum.max()
    %{acc | rows: [Enum.map(0..last, &Map.get(row, &1, "")) | acc.rows], row: nil}
  end

  defp sheet_event({:start, "c", attrs}, acc) do
    column = column(attrs["r"]) || next_column(acc.row || %{})
    %{acc | cell: %{column: column, type: attrs["t"], style: attrs["s"]}, text: []}
  end

  defp sheet_event({:start, name, _attrs}, %{cell: %{}} = acc) when name in ["v", "t"],
    do: if(acc.in_phonetic, do: acc, else: %{acc | in_value: true})

  defp sheet_event({:end, name}, acc) when name in ["v", "t"], do: %{acc | in_value: false}
  defp sheet_event({:start, "rPh", _attrs}, acc), do: %{acc | in_phonetic: true}
  defp sheet_event({:end, "rPh"}, acc), do: %{acc | in_phonetic: false}
  defp sheet_event({:text, text}, %{in_value: true} = acc), do: %{acc | text: [acc.text | text]}

  defp sheet_event({:end, "c"}, %{cell: cell} = acc) do
    value = acc.text |> IO.iodata_to_binary() |> cell_value(cell, acc.context)
    row = if value == "", do: acc.row, else: Map.put(acc.row || %{}, cell.column, value)
    %{acc | row: row, cell: nil, text: nil}
  end

  defp sheet_event(_event, acc), do: acc

  defp column(ref) do
    case Regex.run(~r/\A([A-Z]+)\d*\z/, ref || "", capture: :all_but_first) do
      [letters] -> letters |> String.to_charlist() |> Enum.reduce(0, &(&2 * 26 + &1 - ?A + 1)) |> Kernel.-(1)
      nil -> nil
    end
  end

  defp next_column(row), do: (row |> Map.keys() |> Enum.max(fn -> -1 end)) + 1

  defp cell_value("", _cell, _context), do: ""

  defp cell_value(raw, %{type: "s"}, %{shared: shared}) do
    case Integer.parse(raw) do
      {index, ""} when index >= 0 and index < tuple_size(shared) -> elem(shared, index)
      _missing -> ""
    end
  end

  defp cell_value(raw, %{type: "b"}, _context), do: if(raw == "1", do: "TRUE", else: "FALSE")
  defp cell_value(raw, %{type: type}, _context) when type in ["str", "inlineStr", "e", "d"], do: raw

  defp cell_value(raw, %{style: style}, context) do
    with kind when kind in [:date, :time, :datetime] <- context.styles[style],
         {serial, ""} <- Float.parse(raw),
         true <- serial >= 0 do
      calendar(serial, kind, context.date1904?)
    else
      _number -> raw
    end
  end

  defp calendar(serial, kind, date1904?) do
    days = trunc(serial)
    seconds = round((serial - days) * 86_400)
    {days, seconds} = if seconds == 86_400, do: {days + 1, 0}, else: {days, seconds}
    time = Time.from_seconds_after_midnight(seconds)

    date =
      cond do
        date1904? -> Date.add(~D[1904-01-01], days)
        days >= 61 -> Date.add(~D[1899-12-30], days)
        true -> Date.add(~D[1899-12-31], days)
      end

    case kind do
      :date -> Date.to_iso8601(date)
      :time -> Time.to_iso8601(time)
      :datetime -> "#{Date.to_iso8601(date)} #{Time.to_iso8601(time)}"
    end
  end

  defp csv(rows), do: Enum.map_join(rows, "", &(Enum.map_join(&1, ",", fn value -> csv_field(value) end) <> "\n"))

  defp csv_field(value) do
    if String.contains?(value, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(value, "\"", "\"\"") <> "\"",
      else: value
  end

  defp parse(nil, _acc, _fun), do: {:error, :unreadable}

  defp parse(xml, acc, fun) do
    if String.contains?(xml, "<!DOCTYPE") do
      {:error, :unreadable}
    else
      handler = fn event, _location, state -> sax_event(event, state, fun) end

      case :xmerl_sax_parser.stream(xml, event_fun: handler, event_state: acc) do
        {:ok, acc, _rest} -> {:ok, acc}
        _failed -> {:error, :unreadable}
      end
    end
  end

  defp sax_event({:startElement, _uri, name, _qualified, attrs}, acc, fun) do
    attrs = Map.new(attrs, fn {_uri, _prefix, attr, value} -> {to_string(attr), :unicode.characters_to_binary(value)} end)
    fun.({:start, to_string(name), attrs}, acc)
  end

  defp sax_event({:endElement, _uri, name, _qualified}, acc, fun), do: fun.({:end, to_string(name)}, acc)
  defp sax_event({:characters, text}, acc, fun), do: fun.({:text, :unicode.characters_to_binary(text)}, acc)
  defp sax_event(_event, acc, _fun), do: acc
end

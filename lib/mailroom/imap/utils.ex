defmodule Mailroom.IMAP.Utils do
  @moduledoc false
  alias Mailroom.BackwardsCompatibleLogger, as: Logger

  def parse_list_only(string) do
    {list, _rest} = parse_list(string)
    list
  end

  def parse_list(string, depth \\ 0, temp \\ nil, acc \\ nil)

  def parse_list(<<"(", rest::binary>>, depth, _temp, acc) do
    {list, rest} = parse_list(rest, depth + 1, nil, [])
    acc = if acc, do: [list | acc], else: list

    if depth == 0 do
      {acc, rest}
    else
      parse_list(rest, depth, nil, acc)
    end
  end

  def parse_list(<<")", rest::binary>>, _depth, temp, acc),
    do: {Enum.reverse(prepend_to_list(acc, temp)), rest}

  def parse_list(<<"\"", _rest::binary>> = string, depth, _temp, acc) do
    {string, rest} = parse_string(string)
    parse_list(rest, depth, string, acc)
  end

  def parse_list(<<"{", rest::binary>>, depth, _temp, acc) do
    {octets, <<"\r\n", rest::binary>>} = read_until(rest, "}")
    octets = String.to_integer(octets)

    case rest do
      <<string::binary-size(octets), rest::binary>> ->
        parse_list(rest, depth, nil, prepend_to_list(acc, string))

      _ ->
        Logger.warning("parse_list: expected literal of size #{octets} but got #{inspect(rest)}")
        {acc, rest}
    end
  end

  def parse_list(<<" ", rest::binary>>, depth, nil, acc),
    do: parse_list(rest, depth, nil, acc)

  def parse_list(<<"\r", rest::binary>>, depth, temp, acc),
    do: parse_list(rest, depth, "\r", prepend_to_list(acc, temp))

  def parse_list(<<" ", rest::binary>>, depth, temp, acc),
    do: parse_list(rest, depth, nil, prepend_to_list(acc, temp))

  def parse_list(<<char::utf8, rest::binary>>, depth, nil, acc),
    do: parse_list(rest, depth, <<char>>, acc)

  def parse_list(<<char::utf8, rest::binary>>, depth, temp, acc),
    do: parse_list(rest, depth, <<temp::binary, char>>, acc)

  def parse_list(<<>>, _depth, temp, acc),
    do: {Enum.reverse(prepend_to_list(acc, temp)), <<>>}

  defp prepend_to_list(nil, item), do: List.wrap(item)
  defp prepend_to_list(list, nil), do: list
  defp prepend_to_list(nil, "NIL"), do: [nil]
  defp prepend_to_list(list, "NIL"), do: [nil | list]
  defp prepend_to_list(list, item), do: [item | list]

  def parse_string_only(string) do
    {string, _} = parse_string(string)
    string
  end

  defp read_until(string, char, acc \\ [])

  defp read_until(<<until, rest::binary>>, <<until>>, acc),
    do: {:erlang.iolist_to_binary(Enum.reverse(acc)), rest}

  defp read_until(<<char, rest::binary>>, until, acc),
    do: read_until(rest, until, [char | acc])

  def parse_string(string),
    do: do_parse_string(String.next_grapheme(string), false, [])

  defp do_parse_string({"\\", rest}, inquotes, acc) do
    {grapheme, rest} = String.next_grapheme(rest)
    do_parse_string(String.next_grapheme(rest), inquotes, [grapheme | acc])
  end

  defp do_parse_string({"\"", rest}, false, acc),
    do: do_parse_string(String.next_grapheme(rest), true, acc)

  defp do_parse_string({"\"", rest}, true, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), rest}

  defp do_parse_string({" ", rest}, false, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), <<" ", rest::binary>>}

  defp do_parse_string({"\r\n", rest}, false, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), <<"\r\n", rest::binary>>}

  defp do_parse_string({nil, rest}, false, acc),
    do: {IO.iodata_to_binary(Enum.reverse(acc)), <<" ", rest::binary>>}

  defp do_parse_string({grapheme, rest}, inquotes, acc),
    do: do_parse_string(String.next_grapheme(rest), inquotes, [grapheme | acc])

  def items_to_list(list, acc \\ [])

  def items_to_list([], [" " | acc]),
    do: Enum.reverse([")" | acc])

  def items_to_list(list, []),
    do: items_to_list(list, ["("])

  def items_to_list([head | tail], acc),
    do: items_to_list(tail, [" ", item_to_string(head) | acc])

  def items_to_list(non_list, acc),
    do: items_to_list(List.wrap(non_list), acc)

  defp item_to_string(string) when is_binary(string), do: string

  [
    # STATUS
    messages: "MESSAGES",
    recent: "RECENT",
    unseen: "UNSEEN",
    uid_next: "UIDNEXT",
    uid_validity: "UIDVALIDITY",
    # FETCH
    all: "ALL",
    answered: "ANSWERED",
    fast: "FAST",
    full: "FULL",
    body: "BODY",
    # "BODY[<section>]<<partial>>",
    # "BODY.PEEK[<section>]<<partial>>",
    body_structure: "BODYSTRUCTURE",
    envelope: "ENVELOPE",
    flags: "FLAGS",
    internal_date: "INTERNALDATE",
    rfc822: "RFC822",
    rfc822_header: "RFC822.HEADER",
    rfc822_size: "RFC822.SIZE",
    rfc822_text: "RFC822.TEXT",
    uid: "UID",
    header: "BODY.PEEK[HEADER]"
  ]
  |> Enum.each(fn {atom, string} ->
    defp item_to_string(unquote(atom)), do: unquote(string)
    defp item_to_atom(unquote(string)), do: unquote(atom)
  end)

  defp item_to_atom(string), do: string

  def list_to_items(list, acc \\ %{})
  def list_to_items([], acc), do: acc

  def list_to_items([item, value | tail], acc),
    do: list_to_items(tail, Map.put_new(acc, item_to_atom(item), value))

  def list_to_status_items(list, acc \\ %{})
  def list_to_status_items([], acc), do: acc

  def list_to_status_items([item, count | tail], acc),
    do: list_to_status_items(tail, Map.put_new(acc, item_to_atom(item), parse_number(count)))

  def flags_to_list(list, acc \\ [])

  def flags_to_list([], [" " | acc]),
    do: Enum.reverse([")" | acc])

  def flags_to_list(list, []),
    do: flags_to_list(list, ["("])

  def flags_to_list([head | tail], acc),
    do: flags_to_list(tail, [" ", flag_to_string(head) | acc])

  def flags_to_list(non_list, acc),
    do: flags_to_list(List.wrap(non_list), acc)

  defp flag_to_string(string) when is_binary(string), do: string

  [
    seen: "\\Seen",
    answered: "\\Answered",
    flagged: "\\Flagged",
    deleted: "\\Deleted",
    draft: "\\Draft",
    recent: "\\Recent"
  ]
  |> Enum.each(fn {atom, string} ->
    defp flag_to_string(unquote(atom)), do: unquote(string)
    defp flag_to_atom(unquote(string)), do: unquote(atom)
  end)

  defp flag_to_atom(string), do: string

  def list_to_flags(list),
    do: Enum.map(list, &flag_to_atom/1)

  def parse_number(string, acc \\ "")

  0..9
  |> Enum.map(&Integer.to_string/1)
  |> Enum.each(fn digit ->
    def parse_number(<<unquote(digit), rest::binary>>, acc),
      do: parse_number(rest, <<acc::binary, unquote(digit)>>)
  end)

  def parse_number(_, acc),
    do: String.to_integer(acc)

  @doc """
  Formats a `DateTime` as an IMAP date-time (RFC 3501), as used by `APPEND`:
  `dd-Mon-yyyy hh:mm:ss +zzzz`, the day padded with a space. The offset is the
  date-time's own, including any daylight saving time.

  Uses `Calendar.strftime/2` where available (Elixir 1.11 and later), and
  a hand-written implementation otherwise.

  ## Examples

      iex> format_timestamp(~U[2026-03-05 09:05:07Z])
      " 5-Mar-2026 09:05:07 +0000"

      iex> format_timestamp(%{
      ...>   ~U[2026-12-24 23:59:00Z]
      ...>   | utc_offset: 3600,
      ...>     std_offset: 3600,
      ...>     time_zone: "Europe/Berlin",
      ...>     zone_abbr: "CEST"
      ...> })
      "24-Dec-2026 23:59:00 +0200"

  """
  @spec format_timestamp(DateTime.t()) :: String.t()
  if Code.ensure_loaded?(Calendar) && function_exported?(Calendar, :strftime, 2) do
    def format_timestamp(%DateTime{} = date_time),
      do: Calendar.strftime(date_time, "%_d-%b-%Y %H:%M:%S %z")
  else
    def format_timestamp(%DateTime{} = date_time) do
      offset = date_time.utc_offset + date_time.std_offset
      sign = if offset < 0, do: "-", else: "+"
      offset_minutes = div(abs(offset), 60)

      IO.iodata_to_binary([
        String.pad_leading(Integer.to_string(date_time.day), 2),
        "-",
        Enum.at(~w[Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec], date_time.month - 1),
        "-",
        String.pad_leading(Integer.to_string(date_time.year), 4, "0"),
        " ",
        pad_two_digits(date_time.hour),
        ":",
        pad_two_digits(date_time.minute),
        ":",
        pad_two_digits(date_time.second),
        " ",
        sign,
        pad_two_digits(div(offset_minutes, 60)),
        pad_two_digits(rem(offset_minutes, 60))
      ])
    end

    # Zero-pads to two digits: pad_two_digits(7) #=> "07", pad_two_digits(42) #=> "42"
    defp pad_two_digits(number), do: String.pad_leading(Integer.to_string(number), 2, "0")
  end

  def parse_timestamp(
        <<date::binary-size(2), "-", month::binary-size(3), "-", year::binary-size(4), " ",
          hour::binary-size(2), ":", minute::binary-size(2), ":", second::binary-size(2), " ",
          timezone::binary-size(3), _rest::binary>>
      ) do
    Mail.Parsers.RFC2822.to_datetime(
      date <>
        " " <>
        month <>
        " " <> year <> " " <> hour <> ":" <> minute <> ":" <> second <> " (" <> timezone <> ")"
    )
  end

  def quote_string(string),
    do: do_quote_string(String.next_grapheme(string), ["\""])

  defp do_quote_string({"\"", rest}, acc),
    do: do_quote_string(String.next_grapheme(rest), ["\\\"" | acc])

  defp do_quote_string({grapheme, rest}, acc),
    do: do_quote_string(String.next_grapheme(rest), [grapheme | acc])

  defp do_quote_string(nil, acc),
    do: IO.iodata_to_binary(Enum.reverse(["\"" | acc]))

  def numbers_to_sequences([]), do: []

  def numbers_to_sequences(list) do
    list
    |> Enum.sort()
    |> Enum.uniq()
    |> do_numbers_to_sequences(nil, [])
  end

  defp do_numbers_to_sequences([], temp, acc),
    do: [temp | acc] |> Enum.reverse()

  defp do_numbers_to_sequences([number | tail], nil, acc),
    do: do_numbers_to_sequences(tail, number, acc)

  defp do_numbers_to_sequences([number | tail], temp, acc) when number - 1 == temp,
    do: do_numbers_to_sequences(tail, temp..number, acc)

  defp do_numbers_to_sequences([number | tail], %Range{first: first, last: last}, acc)
       when number - 1 == last,
       do: do_numbers_to_sequences(tail, first..number, acc)

  defp do_numbers_to_sequences(list, temp, acc),
    do: do_numbers_to_sequences(list, nil, [temp | acc])
end

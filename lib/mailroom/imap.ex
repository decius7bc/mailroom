defmodule Mailroom.IMAP do
  alias Mailroom.BackwardsCompatibleLogger, as: Logger
  use GenServer

  import Mailroom.IMAP.Utils
  alias Mailroom.IMAP.{Envelope, BodyStructure}

  defmodule State do
    @moduledoc false
    defstruct socket: nil,
              state: :unauthenticated,
              ssl: false,
              ssl_opts: [],
              debug: false,
              cmd_map: %{},
              cmd_number: 1,
              capability: [],
              flags: [],
              permanent_flags: [],
              mode: :normal,
              uid_validity: nil,
              uid_next: nil,
              unseen: 0,
              highest_mod_seq: nil,
              recent: 0,
              exists: 0,
              temp: nil,
              mailbox: nil,
              idle_caller: nil,
              idle_reply_msg: nil,
              idle_timer: nil,
              literal: nil,
              literal_wait: nil,
              pending: []
  end

  @moduledoc """
  Handles communication with a IMAP server.

  ## Example:

      {:ok, client} = #{inspect(__MODULE__)}.connect("imap.server", "username", "password")
      client
      |> #{inspect(__MODULE__)}.list
      |> Enum.each(fn(mail) ->
        message =
          client
          |> #{inspect(__MODULE__)}.retrieve(mail)
          |> Enum.join("\\n")
        # … process message
        #{inspect(__MODULE__)}.delete(client, mail)
      end)
      #{inspect(__MODULE__)}.reset(client)
      #{inspect(__MODULE__)}.close(client)
  """

  alias Mailroom.Socket

  @doc """
  Connect to the IMAP server

  The following options are available:

    - `ssl` - default `false`, connect via SSL or not
    - `port` - default `110` (`995` if SSL), the port to connect to
    - `timeout` - default `15_000`, the timeout for connection and communication

  ## Examples:

      #{inspect(__MODULE__)}.connect("imap.server", "me", "secret", ssl: true)
      {:ok, pid}
  """
  def connect(server, username, password, options \\ []) do
    opts = parse_opts(options)

    with {:ok, pid} <- GenServer.start_link(__MODULE__, opts),
         {:ok, _} <- GenServer.call(pid, {:connect, server, opts.port, opts.ssl_opts}),
         {:ok, _msg} <- login(pid, username, password) do
      {:ok, pid}
    end
  end

  defp parse_opts(opts, acc \\ %{ssl: false, port: nil, debug: false, ssl_opts: []})

  defp parse_opts([], acc),
    do: set_default_port(acc)

  defp parse_opts([{:ssl, ssl} | tail], acc),
    do: parse_opts(tail, Map.put(acc, :ssl, ssl))

  defp parse_opts([{:ssl_opts, ssl_opts} | tail], acc),
    do: parse_opts(tail, Map.put(acc, :ssl_opts, ssl_opts))

  defp parse_opts([{:port, port} | tail], acc),
    do: parse_opts(tail, Map.put(acc, :port, port))

  defp parse_opts([{:debug, debug} | tail], acc),
    do: parse_opts(tail, Map.put(acc, :debug, debug))

  defp parse_opts([_ | tail], acc),
    do: parse_opts(tail, acc)

  defp set_default_port(%{port: nil, ssl: false} = opts),
    do: %{opts | port: 143}

  defp set_default_port(%{port: nil, ssl: true} = opts),
    do: %{opts | port: 993}

  defp set_default_port(opts),
    do: opts

  defp login(pid, username, password) do
    case GenServer.call(pid, {:login, username, password}) do
      {:ok, msg} -> {:ok, msg}
      {:error, reason} -> {:error, {:authentication, reason}}
    end
  end

  @doc """
  Set the mode of the IMAP connection

  The following modes are available:

    - `:normal` - default, the mode is not set
    - `:uid` - the mode is set to UID

  In normal mode, messages numbers are used to identify messages.
  In UID mode, message UIDs are used to identify messages and the UID command used as a prefix to other commands.
  """
  def mode(pid, mode) when mode in [:normal, :uid],
    do: GenServer.call(pid, {:mode, mode}) && pid

  def select(pid, mailbox_name),
    do: GenServer.call(pid, {:select, mailbox_name}) && pid

  def examine(pid, mailbox_name),
    do: GenServer.call(pid, {:examine, mailbox_name}) && pid

  def list(pid, reference \\ "", mailbox_name \\ "*"),
    do: GenServer.call(pid, {:list, reference, mailbox_name})

  def status(pid, mailbox_name, items),
    do: GenServer.call(pid, {:status, mailbox_name, items})

  @typedoc "A quota root with its resources, each mapped to `{usage, limit}`"
  @type quota_root :: %{
          root: String.t(),
          resources: %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}
        }

  @doc ~S"""
  Gets the quota roots of a mailbox and their quotas (RFC 2087 / RFC 9208 `GETQUOTAROOT`)

  Returns one entry per quota root, in the order the server lists them.
  Resource names are uppercased. `STORAGE` values are in KiB, as the server
  sends them. A root the server sends no `QUOTA` line for has `resources: %{}`.

  Returns `{:error, reason}` if the server rejects the command with `NO`, for
  example because it lacks the `QUOTA` capability.

  ## Examples:

      > IMAP.get_quota_root(client, "INBOX")
      {:ok, [%{root: "", resources: %{"STORAGE" => {10, 512}}}]}
  """
  @spec get_quota_root(GenServer.server(), String.t() | :inbox) ::
          {:ok, [quota_root()]} | {:error, String.t()}
  def get_quota_root(pid, mailbox_name),
    do: GenServer.call(pid, {:get_quota_root, mailbox_name})

  @doc ~S"""
  Fetches the items for the specified message or range of messages

  ## Examples:

      > IMAP.fetch(client, 1, [:uid])
      #…
      > IMAP.fetch(client, 1..3, [:fast, :uid])
      #…
  """
  def fetch(pid, number_or_range, items_list, func \\ nil, opts \\ []) do
    {:ok, list} =
      GenServer.call(
        pid,
        {:fetch, number_or_range, items_list},
        Keyword.get(opts, :timeout, 300_000)
      )

    if func do
      Enum.each(list, func)
      pid
    else
      {:ok, list}
    end
  end

  def search(pid, query, items_list \\ nil, func \\ nil) do
    {:ok, list} = GenServer.call(pid, {:search, query}, 60_000)

    if func do
      list
      |> numbers_to_sequences
      |> Enum.each(fn number_or_range ->
        {:ok, list} = fetch(pid, number_or_range, items_list)
        Enum.each(list, func)
      end)

      pid
    else
      {:ok, list}
    end
  end

  def each(pid, items_list \\ [:envelope], func) do
    pid
    |> email_count
    |> split_into_ranges(100)
    |> Enum.each(fn range ->
      fetch(pid, range, items_list, fn {msg_id, response} ->
        func.({msg_id, response})
      end)
    end)

    pid
  end

  defp split_into_ranges(0, _chunks), do: []
  defp split_into_ranges(length, chunks, start \\ 0)

  defp split_into_ranges(length, chunks, start) when start + chunks < length do
    [(start + 1)..(start + chunks) | split_into_ranges(length, chunks, start + chunks)]
  end

  defp split_into_ranges(length, _chunks, start) do
    [(start + 1)..length]
  end

  def remove_flags(pid, number_or_range, flags, opts \\ []),
    do: GenServer.call(pid, {:remove_flags, number_or_range, flags, opts}) |> ok!(pid, "STORE")

  def add_flags(pid, number_or_range, flags, opts \\ []),
    do: GenServer.call(pid, {:add_flags, number_or_range, flags, opts}) |> ok!(pid, "STORE")

  def set_flags(pid, number_or_range, flags, opts \\ []),
    do: GenServer.call(pid, {:set_flags, number_or_range, flags, opts}) |> ok!(pid, "STORE")

  def copy(pid, sequence, mailbox_name),
    do: GenServer.call(pid, {:copy, sequence, mailbox_name}) |> ok!(pid, "COPY")

  @append_timeout 60_000
  @append_ask_timeout 15_000

  @doc ~S"""
  Appends a message to a mailbox (`APPEND`), optionally with flags.

  The message is the raw RFC 822 content, with CRLF line endings. It's
  sent as a synchronizing literal once the server asks for it; other
  commands sent to the client in the meantime wait until it's sent. Raises
  a `Mailroom.IMAP.CommandError` if the server rejects it, e.g. as the
  mailbox doesn't exist or its quota is exceeded.

  Waiting commands keep their own call timeouts, mostly the default 5
  seconds, while the server may take up to `:ask_timeout` to ask for the
  message. A caller that times out meanwhile exits, but its command is
  still sent afterwards: e.g. an `expunge/1` the caller considers failed may
  still remove messages.

  If the server doesn't ask for the message within `:ask_timeout`, raises a
  `Mailroom.IMAP.CommandError` and closes the connection: the server may
  still read whatever is sent next as the message, so the connection can't be
  used safely anymore.

  The mailbox is a name or `:inbox`. Raises an `ArgumentError` for a `:date`
  that isn't a `DateTime` or an invalid `:timeout` or `:ask_timeout`, and a
  `FunctionClauseError` for an unknown flag, without affecting the connection.

  Returns the client, so calls can be piped.

  ## Options
   - `:date` - (`DateTime`) the internal date to give the message, e.g. the
     date it was originally received. Defaults to the server's current time.
   - `:timeout` - (non-negative integer or `:infinity`) number of milliseconds
     to wait for the whole APPEND: the server asking for the message, sending
     it and the server accepting it. Exits the caller when exceeded, like
     `GenServer.call/3`, while the APPEND itself may still complete. Keep it
     above `:ask_timeout`, so a server that never asks for the message raises
     instead. Defaults to `60_000` (1 minute).
   - `:ask_timeout` - (non-negative integer) number of milliseconds to wait
     for the server to ask for the message, before closing the connection.
     Defaults to `15_000` (15 seconds).

  ## Examples

  Store a sent message, marked as read:

      client
      |> IMAP.append("Sent", "Subject: Hello\r\n\r\nHi", [:seen])
      |> IMAP.logout()

  Allow more time for a large message over a slow connection:

      IMAP.append(client, "Sent", large_message, [:seen], timeout: 300_000)

  Keep the date a message was originally received when archiving it:

      IMAP.append(client, "Archive", message, [], date: ~U[2026-03-05 09:05:07Z])
      # sends: APPEND "Archive" " 5-Mar-2026 09:05:07 +0000" {...}

  A missing mailbox raises:

      IMAP.append(client, "Missing", message)
      ** (Mailroom.IMAP.CommandError) IMAP APPEND failed: [TRYCREATE] Mailbox doesn't exist

  """
  @spec append(
          GenServer.server(),
          String.t() | :inbox,
          binary(),
          [atom() | String.t()],
          date: DateTime.t(),
          timeout: timeout(),
          ask_timeout: non_neg_integer()
        ) :: GenServer.server()
  def append(pid, mailbox_name, message, flags \\ [], opts \\ [])
      when (is_binary(mailbox_name) or mailbox_name == :inbox) and is_binary(message) do
    timeout = append_timeout(Keyword.get(opts, :timeout, @append_timeout))
    ask_timeout = append_ask_timeout(Keyword.get(opts, :ask_timeout, @append_ask_timeout))

    # Built here, so invalid arguments raise for the caller, not in the client
    command = [
      "APPEND",
      " ",
      quote_string(append_mailbox(mailbox_name)),
      append_flags(flags),
      append_date(Keyword.get(opts, :date)),
      " {",
      Integer.to_string(byte_size(message)),
      "}"
    ]

    pid
    |> GenServer.call({:append, command, message, ask_timeout}, timeout)
    |> ok!(pid, "APPEND")
  end

  def expunge(pid),
    do: GenServer.call(pid, :expunge) |> ok!(pid, "EXPUNGE")

  defp ok!({:ok, _}, pid, _command), do: pid

  defp ok!({:error, reason}, _pid, command),
    do: raise(Mailroom.IMAP.CommandError, command: command, reason: reason)

  @doc ~S"""
  ## Options
   - `:timeout` - (integer) number of milliseconds before terminating the idle command if no update has been received. Defaults to `1_500_00` (25 minutes)
  """
  def idle(pid, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1_500_000)
    GenServer.call(pid, {:idle, timeout}, :infinity) && pid
  end

  def idle(pid, callback_pid, callback_message, opts \\ []) when is_pid(callback_pid) do
    timeout = Keyword.get(opts, :timeout, 1_500_000)
    GenServer.cast(pid, {:idle, timeout, callback_pid, callback_message}) && pid
  end

  def cancel_idle(pid) do
    GenServer.call(pid, :cancel_idle) && pid
  end

  def close(pid),
    do: GenServer.call(pid, :close) && pid

  def logout(pid),
    do: GenServer.call(pid, :logout) && pid

  def email_count(pid),
    do: GenServer.call(pid, :email_count)

  def recent_count(pid),
    do: GenServer.call(pid, :recent_count)

  def unseen_count(pid),
    do: GenServer.call(pid, :unseen_count)

  def mailbox(pid),
    do: GenServer.call(pid, :mailbox)

  def state(pid),
    do: GenServer.call(pid, :state)

  def init(opts) do
    {:ok, %State{debug: opts.debug, ssl: opts.ssl}}
  end

  # While an APPEND waits for the server to ask for its literal, anything sent
  # would be read as part of the literal, so other requests wait their turn
  def handle_call(request, from, %{literal: literal} = state) when is_binary(literal),
    do: {:noreply, hold(state, {:call, request, from})}

  def handle_call({:connect, server, port, ssl_opts}, from, state) do
    server
    |> Socket.connect(port,
      ssl: state.ssl,
      debug: state.debug,
      active: true,
      ssl_opts: ssl_opts
    )
    |> case do
      {:ok, socket} ->
        {:noreply, %{state | socket: socket, cmd_map: %{connect: from}}}

      {:error, _} ->
        {:reply, {:error, :unable_to_connect}, state}
    end
  end

  def handle_call({:login, username, password}, from, %{capability: capability} = state) do
    if Enum.member?(capability, "STARTTLS") do
      {:noreply,
       send_command(from, "STARTTLS", %{state | temp: %{username: username, password: password}})}
    else
      {:noreply,
       send_command(
         from,
         ["LOGIN", " ", quote_string(username), " ", quote_string(password)],
         state
       )}
    end
  end

  def handle_call({:mode, mode}, _from, state),
    do: {:reply, mode, %{state | mode: mode}}

  def handle_call({:select, :inbox}, from, state),
    do: handle_call({:select, "INBOX"}, from, state)

  def handle_call({:select, mailbox}, from, state),
    do: {:noreply, send_command(from, ["SELECT", " ", mailbox], %{state | temp: mailbox})}

  def handle_call({:examine, :inbox}, from, state),
    do: handle_call({:examine, "INBOX"}, from, state)

  def handle_call({:examine, mailbox}, from, state),
    do: {:noreply, send_command(from, ["EXAMINE", " ", mailbox], %{state | temp: mailbox})}

  def handle_call({:list, reference, mailbox_name}, from, state) do
    {:noreply,
     send_command(
       from,
       ["LIST", " ", quote_string(reference), " ", quote_string(mailbox_name)],
       state
     )}
  end

  def handle_call({:status, mailbox_name, items}, from, state) do
    {:noreply,
     send_command(
       from,
       ["STATUS", " ", quote_string(mailbox_name), " ", items_to_list(items)],
       state
     )}
  end

  def handle_call({:get_quota_root, :inbox}, from, state),
    do: handle_call({:get_quota_root, "INBOX"}, from, state)

  def handle_call({:get_quota_root, mailbox_name}, from, state) do
    {:noreply,
     send_command(from, ["GETQUOTAROOT", " ", quote_string(mailbox_name)], %{
       state
       | temp: %{quota_roots: [], quotas: %{}}
     })}
  end

  def handle_call({:fetch, sequence, items}, from, state) do
    {:noreply,
     send_command(from, ["FETCH", " ", to_sequence(sequence), " ", items_to_list(items)], %{
       state
       | temp: []
     })}
  end

  def handle_call({:search, query}, from, state),
    do: {:noreply, send_command(from, ["SEARCH", " ", query], %{state | temp: []})}

  [remove_flags: "-FLAGS", add_flags: "+FLAGS", set_flags: "FLAGS"]
  |> Enum.each(fn {func_name, command} ->
    def handle_call({unquote(func_name), sequence, flags, opts}, from, state) do
      {:noreply,
       send_command(
         from,
         [
           "STORE",
           " ",
           to_sequence(sequence),
           " ",
           unquote(command),
           store_silent(opts),
           " ",
           flags_to_list(flags)
         ],
         %{state | temp: []}
       )}
    end
  end)

  def handle_call({:copy, sequence, mailbox_name}, from, state) do
    {:noreply,
     send_command(
       from,
       ["COPY", " ", to_sequence(sequence), " ", quote_string(mailbox_name)],
       state
     )}
  end

  def handle_call({:append, command, message, ask_timeout}, from, state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:literal_timeout, ref}, ask_timeout)
    literal_wait = {cmd_tag(state.cmd_number), ref, timer, ask_timeout}

    {:noreply,
     send_command(from, command, %{state | literal: message, literal_wait: literal_wait})}
  end

  def handle_call(:expunge, from, state),
    do: {:noreply, send_command(from, "EXPUNGE", state)}

  def handle_call({:idle, timeout}, from, state) do
    timer = Process.send_after(self(), :idle_timeout, timeout)
    {:noreply, send_command(from, "IDLE", %{state | idle_caller: from, idle_timer: timer})}
  end

  def handle_call(
        :cancel_idle,
        _from,
        %{socket: socket, idle_caller: caller, idle_timer: timer} = state
      ) do
    if caller do
      cancel_idle(socket, timer)
    end

    {:reply, :ok, state}
  end

  def handle_call(:close, from, state),
    do: {:noreply, send_command(from, "CLOSE", state)}

  def handle_call(:logout, from, state),
    do: {:noreply, send_command(from, "LOGOUT", %{state | state: :logging_out})}

  def handle_call(:email_count, _from, %{exists: exists} = state),
    do: {:reply, exists, state}

  def handle_call(:recent_count, _from, %{recent: recent} = state),
    do: {:reply, recent, state}

  def handle_call(:unseen_count, _from, %{unseen: unseen} = state),
    do: {:reply, unseen, state}

  def handle_call(:mailbox, _from, %{mailbox: mailbox} = state),
    do: {:reply, mailbox, state}

  def handle_call(:state, _from, %{state: connection_state} = state),
    do: {:reply, connection_state, state}

  def handle_cast(request, %{literal: literal} = state) when is_binary(literal),
    do: {:noreply, hold(state, {:cast, request})}

  def handle_cast({:idle, timeout, reply_to, reply_with}, state) do
    timer = Process.send_after(self(), :idle_timeout, timeout)

    {:noreply,
     send_command(nil, "IDLE", %{
       state
       | idle_caller: reply_to,
         idle_reply_msg: reply_with,
         idle_timer: timer
     })}
  end

  def handle_info({:ssl, _socket, msg}, state) do
    if state.debug, do: IO.write(["> [ssl] ", msg])
    handle_response(msg, state)
  end

  def handle_info({:tcp, _socket, msg}, state) do
    if state.debug, do: IO.write(["> [tcp] ", msg])
    handle_response(msg, state)
  end

  def handle_info(:idle_timeout, %{socket: socket} = state) do
    cancel_idle(socket, nil)
    {:noreply, state}
  end

  # The server never asked for the literal of an APPEND. It may still read
  # whatever is sent next as the literal, so the connection is closed; held
  # requests exit as for any closed connection
  def handle_info(
        {:literal_timeout, ref},
        %{literal_wait: {cmd_tag, ref, _timer, ask_timeout}, cmd_map: cmd_map} = state
      ) do
    Logger.warning(
      "IMAP server didn't ask for the message of #{cmd_tag} APPEND within #{ask_timeout}ms, closing the connection"
    )

    GenServer.reply(
      cmd_map[cmd_tag].caller,
      {:error, "timed out waiting for the server to ask for the message"}
    )

    {:stop, :normal, state}
  end

  # Fired after its literal was sent or rejected
  def handle_info({:literal_timeout, _ref}, state),
    do: {:noreply, state}

  def handle_info({:ssl_closed, _}, state) do
    # SSL connection closed - this is normal when logging out
    # Check if we're in the process of logging out
    if state.state == :logged_out or state.state == :logging_out do
      # Expected - connection closed after logout
      {:stop, :normal, state}
    else
      # Unexpected close - log it but stop normally to avoid error logs
      Logger.debug("IMAP SSL connection closed (state: #{state.state})")
      {:stop, :normal, state}
    end
  end

  def terminate(_reason, %{socket: socket} = _state) when not is_nil(socket) do
    # Try to close the socket gracefully on termination
    try do
      Socket.close(socket)
    rescue
      _ -> :ok
    end

    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp cancel_idle(socket, timer) do
    if timer, do: Process.cancel_timer(timer)
    :ok = Socket.send(socket, ["DONE\r\n"])
  end

  defp handle_response(
         <<"* OK ", msg::binary>>,
         %{state: :unauthenticated, cmd_map: %{connect: caller} = cmd_map} = state
       ) do
    state = process_connection_message(msg, state)
    GenServer.reply(caller, {:ok, msg})
    {:noreply, %{state | cmd_map: Map.delete(cmd_map, :connect)}}
  end

  defp handle_response(<<"* OK [PERMANENTFLAGS ", msg::binary>>, state),
    do: {:noreply, %{state | permanent_flags: parse_list_only(msg)}}

  defp handle_response(<<"* OK [UIDVALIDITY ", msg::binary>>, state),
    do: {:noreply, %{state | uid_validity: parse_number(msg)}}

  defp handle_response(<<"* OK [UNSEEN ", msg::binary>>, state),
    do: {:noreply, %{state | unseen: parse_number(msg)}}

  defp handle_response(<<"* OK [UIDNEXT ", msg::binary>>, state),
    do: {:noreply, %{state | uid_next: parse_number(msg)}}

  defp handle_response(<<"* OK [HIGHESTMODSEQ ", msg::binary>>, state),
    do: {:noreply, %{state | highest_mod_seq: parse_number(msg)}}

  defp handle_response(<<"* OK [CAPABILITY ", msg::binary>>, state) do
    {:noreply, %{state | capability: parse_capability(msg)}}
  end

  defp handle_response(<<"* CAPABILITY ", msg::binary>>, state),
    do: {:noreply, %{state | capability: parse_capability(msg)}}

  defp handle_response(<<"* LIST ", rest::binary>>, %{temp: temp} = state) do
    {flags, <<" ", rest::binary>>} = parse_list(rest)
    {delimiter, <<" ", rest::binary>>} = parse_string(rest)
    mailbox = parse_string_only(rest)
    {:noreply, %{state | temp: [{mailbox, delimiter, flags} | List.wrap(temp)]}}
  end

  defp handle_response(<<"* STATUS ", rest::binary>>, state) do
    {_mailbox, <<rest::binary>>} = parse_string(rest)
    response = parse_list_only(rest)
    response = list_to_status_items(response)
    {:noreply, %{state | temp: response}}
  end

  defp handle_response(<<"* FLAGS ", msg::binary>>, state),
    do: {:noreply, %{state | flags: parse_list_only(msg)}}

  defp handle_response(<<"* SEARCH ", msg::binary>>, state) do
    sequence_numbers =
      msg
      |> trim()
      |> String.split(" ")
      |> Enum.map(&String.to_integer/1)

    {:noreply, %{state | temp: sequence_numbers}}
  end

  defp handle_response(<<"* SEARCH", _msg::binary>>, state),
    do: {:noreply, state}

  defp handle_response(<<"* BYE ", _msg::binary>>, state),
    do: {:noreply, state}

  defp handle_response(
         <<"* QUOTAROOT ", rest::binary>>,
         %{temp: %{quota_roots: _} = temp} = state
       ) do
    {_mailbox, rest} = parse_string(rest)
    roots = parse_quota_roots(rest, [])

    {:noreply, %{state | temp: %{temp | quota_roots: temp.quota_roots ++ roots}}}
  end

  defp handle_response(<<"* QUOTA ", rest::binary>>, %{temp: %{quotas: quotas} = temp} = state) do
    {root, rest} = parse_string(rest)

    resources =
      rest
      |> String.trim_leading()
      |> parse_list_only()
      |> quota_resources(%{})

    quotas = Map.update(quotas, root, resources, &Map.merge(&1, resources))

    {:noreply, %{state | temp: %{temp | quotas: quotas}}}
  end

  # Unsolicited QUOTA/QUOTAROOT responses outside GETQUOTAROOT are ignored
  defp handle_response(<<"* QUOTAROOT ", _msg::binary>>, state),
    do: {:noreply, state}

  defp handle_response(<<"* QUOTA ", _msg::binary>>, state),
    do: {:noreply, state}

  defp handle_response(<<"* ", msg::binary>>, state) do
    case String.split(msg, " ", parts: 3) do
      [number, "EXISTS\r\n"] ->
        handle_exists(String.to_integer(number), state)

      [number, "RECENT\r\n"] ->
        {:noreply, %{state | recent: String.to_integer(number)}}

      [_number, "EXPUNGE\r\n"] ->
        {:noreply, %{state | exists: state.exists - 1}}

      [number, "FETCH", rest] ->
        data = process_fetch_data(rest, state)

        {:noreply,
         %{state | temp: [{String.to_integer(number), parse_fetch_response(data)} | state.temp]}}

      # Ignore OK Still here response during IDLE
      ["OK" | _rest] ->
        {:noreply, state}

      _ ->
        Logger.warning("Unknown untagged response: #{msg}")
        {:noreply, state}
    end
  end

  # The server is ready for the literal of an APPEND, e.g. after
  # `A002 APPEND "Sent" {2}` it answers `+ Ready for literal data`: sends
  # "Hi\r\n" and then whatever requests were held meanwhile
  defp handle_response(<<"+", _rest::binary>>, %{literal: literal, socket: socket} = state)
       when is_binary(literal) do
    :ok = Socket.send(socket, [literal, "\r\n"])

    {:noreply, release_pending(clear_literal(state))}
  end

  defp handle_response(<<"+ idling", _rest::binary>>, state),
    do: {:noreply, state}

  defp handle_response(<<cmd_tag::binary-size(4), " ", msg::binary>>, state),
    do: handle_tagged_response(cmd_tag, msg, state)

  defp handle_response(msg, state) do
    Logger.warning("handle_response(socket, #{inspect(msg)}, #{inspect(state)})")
    {:noreply, state}
  end

  defp process_fetch_data(data, state) do
    case Regex.run(~r/\A(.+{(\d+)}\r\n)\z/sm, data) do
      [_, initial, bytes] ->
        data = fetch_all_data(String.to_integer(bytes), 0, [initial], state)
        process_fetch_data(data, state)

      _ ->
        data
    end
  end

  defp handle_exists(number, %{socket: socket, idle_caller: caller, idle_timer: timer} = state) do
    if caller do
      cancel_idle(socket, timer)
    end

    {:noreply, %{state | exists: number}}
  end

  defp parse_fetch_response(string) do
    string
    |> parse_list_only
    |> list_to_items
    |> parse_fetch_results
  end

  defp parse_fetch_results(%{} = map) do
    map
    |> Enum.map(fn {key, value} ->
      try do
        parse_fetch_item(key, value)
      rescue
        _ ->
          {key, :error}
      end
    end)
    |> Map.new()
  end

  defp parse_fetch_item(:internal_date, datetime),
    do: {:internal_date, parse_timestamp(datetime)}

  defp parse_fetch_item(:uid, datetime),
    do: {:uid, parse_number(datetime)}

  defp parse_fetch_item(:envelope, envelope),
    do: {:envelope, Envelope.new(envelope)}

  defp parse_fetch_item(:body_structure, body_structure),
    do: {:body_structure, BodyStructure.new(body_structure)}

  defp parse_fetch_item(key, value),
    do: {key, value}

  defp to_sequence(number) when is_integer(number),
    do: Integer.to_string(number)

  defp to_sequence(%Range{first: first, last: first}),
    do: to_sequence(first)

  defp to_sequence(%Range{first: first, last: last}),
    do: [Integer.to_string(first), ":", Integer.to_string(last)]

  # The mailbox of an APPEND:
  #
  #     append_mailbox(:inbox)
  #     #=> "INBOX"
  #
  #     append_mailbox("Sent")
  #     #=> "Sent"
  defp append_mailbox(:inbox), do: "INBOX"
  defp append_mailbox(mailbox_name), do: mailbox_name

  # The optional flag list of an APPEND, with its leading space:
  #
  #     append_flags([])
  #     #=> ""
  #
  #     append_flags([:seen, :flagged])
  #     #=> [" ", ["(", "\\Seen", " ", "\\Flagged", ")"]]
  defp append_flags([]), do: ""
  defp append_flags(flags), do: [" ", flags_to_list(flags)]

  # The optional date-time of an APPEND, quoted and with its leading space:
  #
  #     append_date(nil)
  #     #=> ""
  #
  #     append_date(~U[2026-03-05 09:05:07Z])
  #     #=> [" \"", " 5-Mar-2026 09:05:07 +0000", "\""]
  #
  #     append_date(~N[2026-03-05 09:05:07])
  #     ** (ArgumentError) expected :date to be a DateTime, got: ~N[2026-03-05 09:05:07]
  defp append_date(nil), do: ""
  defp append_date(%DateTime{} = date), do: [" \"", format_timestamp(date), "\""]

  defp append_date(date),
    do: raise(ArgumentError, "expected :date to be a DateTime, got: #{inspect(date)}")

  # The time to wait for an APPEND, as given to GenServer.call/3:
  #
  #     append_timeout(300_000)
  #     #=> 300_000
  #
  #     append_timeout(:infinity)
  #     #=> :infinity
  #
  #     append_timeout(-1)
  #     ** (ArgumentError) expected :timeout to be a non-negative integer or :infinity, got: -1
  defp append_timeout(timeout)
       when (is_integer(timeout) and timeout >= 0) or timeout == :infinity,
       do: timeout

  defp append_timeout(timeout) do
    raise ArgumentError,
          "expected :timeout to be a non-negative integer or :infinity, got: #{inspect(timeout)}"
  end

  # The time to wait for the server to ask for the literal of an APPEND:
  #
  #     append_ask_timeout(15_000)
  #     #=> 15_000
  #
  #     append_ask_timeout(:infinity)
  #     ** (ArgumentError) expected :ask_timeout to be a non-negative integer, got: :infinity
  defp append_ask_timeout(ask_timeout) when is_integer(ask_timeout) and ask_timeout >= 0,
    do: ask_timeout

  defp append_ask_timeout(ask_timeout) do
    raise ArgumentError,
          "expected :ask_timeout to be a non-negative integer, got: #{inspect(ask_timeout)}"
  end

  defp store_silent([]), do: ""

  defp store_silent([{:silent, _} | _tail]),
    do: ".SILENT"

  defp store_silent([_ | tail]),
    do: store_silent(tail)

  defp process_connection_message(<<"[CAPABILITY ", msg::binary>>, state),
    do: %{state | capability: parse_capability(msg)}

  defp process_connection_message(_msg, state), do: state

  defp handle_tagged_response(cmd_tag, <<"OK ", msg::binary>>, %{cmd_map: cmd_map} = state),
    do: process_command_response(cmd_tag, cmd_map[cmd_tag], msg, state)

  # defp handle_tagged_response(cmd_tag, <<"OK ", msg :: binary>>, state),
  #   do: send_reply(cmd_tag, String.strip(msg), state)
  defp handle_tagged_response(cmd_tag, <<"NO ", msg::binary>>, %{cmd_map: cmd_map} = state),
    do: process_command_error(cmd_tag, cmd_map[cmd_tag], msg, state)

  defp handle_tagged_response(_cmd_tag, <<"BAD ", msg::binary>>, _state),
    do: raise("Bad command #{msg}")

  defp process_command_response(
         cmd_tag,
         %{command: <<"UID ", command::binary>>, caller: caller},
         msg,
         %{mode: :uid} = state
       ) do
    process_command_response(cmd_tag, %{command: command, caller: caller}, msg, state)
  end

  defp process_command_response(
         cmd_tag,
         %{command: "STARTTLS", caller: caller},
         _msg,
         %{socket: socket, cmd_map: cmd_map, temp: %{username: username, password: password}} =
           state
       ) do
    {:ok, ssl_socket} = Socket.ssl_client(socket)
    state = %{state | cmd_map: Map.delete(cmd_map, cmd_tag)}
    state = %{state | socket: ssl_socket, capability: nil}

    {:noreply,
     send_command(caller, ["LOGIN", " ", quote_string(username), " ", quote_string(password)], %{
       state
       | temp: nil
     })}
  end

  defp process_command_response(
         cmd_tag,
         %{command: "LOGIN", caller: caller},
         msg,
         %{capability: capability} = state
       ) do
    state = remove_command_from_state(state, cmd_tag)
    state = process_connection_message(msg, state)

    if capability == [] do
      {:noreply, send_command(caller, "CAPABILITY", %{state | temp: msg})}
    else
      send_reply(caller, msg, %{state | state: :authenticated})
    end
  end

  defp process_command_response(
         cmd_tag,
         %{command: "LOGOUT", caller: caller},
         _msg,
         %{temp: {:error, error}} = state
       ) do
    state = remove_command_from_state(state, cmd_tag)
    send_error(caller, error, %{state | state: :logged_out})
  end

  defp process_command_response(cmd_tag, %{command: "LOGOUT", caller: caller}, msg, state) do
    send_reply(caller, msg, %{remove_command_from_state(state, cmd_tag) | state: :logged_out})
  end

  defp process_command_response(
         cmd_tag,
         %{command: "SELECT", caller: caller},
         msg,
         %{temp: temp} = state
       ) do
    send_reply(caller, msg, %{
      remove_command_from_state(state, cmd_tag)
      | state: :selected,
        mailbox: parse_mailbox({temp, msg})
    })
  end

  defp process_command_response(
         cmd_tag,
         %{command: "EXAMINE", caller: caller},
         msg,
         %{temp: temp} = state
       ) do
    send_reply(caller, msg, %{
      remove_command_from_state(state, cmd_tag)
      | state: :selected,
        mailbox: parse_mailbox({temp, msg})
    })
  end

  defp process_command_response(
         cmd_tag,
         %{command: "LIST", caller: caller},
         _msg,
         %{temp: temp} = state
       )
       when is_list(temp),
       do: send_reply(caller, Enum.reverse(temp), remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "STATUS", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, temp, remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "FETCH", caller: caller},
         _msg,
         %{temp: temp} = state
       ) do
    results =
      temp
      |> Enum.reverse()
      |> Enum.sort_by(fn {id, _result} -> id end)
      |> flatten_fetch_results()

    send_reply(caller, results, remove_command_from_state(state, cmd_tag))
  end

  defp process_command_response(
         cmd_tag,
         %{command: "UID FETCH", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, Enum.reverse(temp), remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "SEARCH", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, temp, remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "UID SEARCH", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, temp, remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "STORE", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, Enum.reverse(temp), remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "UID STORE", caller: caller},
         _msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, Enum.reverse(temp), remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "CAPABILITY", caller: caller},
         msg,
         %{temp: temp} = state
       ),
       do: send_reply(caller, temp || msg, remove_command_from_state(state, cmd_tag))

  defp process_command_response(
         cmd_tag,
         %{command: "GETQUOTAROOT", caller: caller},
         _msg,
         %{temp: %{quota_roots: roots, quotas: quotas}} = state
       ) do
    result =
      Enum.map(roots, fn root -> %{root: root, resources: Map.get(quotas, root, %{})} end)

    send_reply(caller, result, %{remove_command_from_state(state, cmd_tag) | temp: nil})
  end

  defp process_command_response(cmd_tag, %{command: "COPY", caller: caller}, msg, state),
    do: send_reply(caller, msg, remove_command_from_state(state, cmd_tag))

  defp process_command_response(cmd_tag, %{command: "APPEND", caller: caller}, msg, state),
    do: send_reply(caller, msg, remove_command_from_state(state, cmd_tag))

  defp process_command_response(cmd_tag, %{command: "EXPUNGE", caller: caller}, msg, state),
    do: send_reply(caller, msg, remove_command_from_state(state, cmd_tag))

  defp process_command_response(cmd_tag, %{command: "CLOSE", caller: caller}, msg, state) do
    send_reply(caller, msg, %{
      remove_command_from_state(state, cmd_tag)
      | state: :authenticated,
        mailbox: nil
    })
  end

  defp process_command_response(
         cmd_tag,
         %{command: "IDLE"},
         _msg,
         %{idle_caller: caller, idle_reply_msg: idle_reply_msg} = state
       )
       when not is_nil(idle_reply_msg) do
    send(caller, idle_reply_msg)

    {:noreply,
     %{
       remove_command_from_state(state, cmd_tag)
       | idle_caller: nil,
         idle_reply_msg: nil,
         idle_timer: nil
     }}
  end

  defp process_command_response(cmd_tag, %{command: "IDLE", caller: caller}, _msg, state) do
    send_reply(caller, :ok, %{
      remove_command_from_state(state, cmd_tag)
      | idle_caller: nil,
        idle_reply_msg: nil,
        idle_timer: nil
    })
  end

  defp process_command_response(cmd_tag, %{command: command}, msg, state) do
    Logger.warning("Command not processed: #{cmd_tag} OK #{msg} - #{command} - #{inspect(state)}")
    {:noreply, state}
  end

  defp process_command_error(cmd_tag, %{command: "LOGIN", caller: caller}, msg, state) do
    state = remove_command_from_state(state, cmd_tag)
    {:noreply, send_command(caller, "LOGOUT", %{state | temp: {:error, msg}})}
  end

  # Rejected before its literal was sent, e.g. for a missing mailbox
  # (`A002 NO [TRYCREATE] Mailbox doesn't exist`): replies the error, drops the
  # literal, and sends the requests held meanwhile
  defp process_command_error(
         cmd_tag,
         %{command: "APPEND", caller: caller},
         msg,
         %{literal_wait: {cmd_tag, _ref, _timer, _ask_timeout}} = state
       ) do
    {:noreply, state} = send_error(caller, msg, remove_command_from_state(state, cmd_tag))

    {:noreply, release_pending(clear_literal(state))}
  end

  defp process_command_error(cmd_tag, %{caller: caller}, msg, state),
    do: send_error(caller, msg, remove_command_from_state(state, cmd_tag))

  # Queues a request until the literal of an APPEND is sent:
  #
  #     hold(%{state | pending: []}, {:call, :expunge, from})
  #     #=> %{state | pending: [{:call, :expunge, from}]}
  #
  #     hold(state, {:cast, {:idle, 1_500_000, pid, :new_mail}})
  #     #=> %{state | pending: state.pending ++ [{:cast, {:idle, ...}}]}
  defp hold(%{pending: pending} = state, request),
    do: %{state | pending: pending ++ [request]}

  # Replays the held requests in order; if one is another APPEND, the rest
  # are held again until its literal is sent:
  #
  #     release_pending(%{state | literal: nil, pending: [{:call, :logout, from}]})
  #     # sends "A005 LOGOUT", returns the state with LOGOUT in cmd_map
  #
  #     release_pending(%{state | literal: nil, pending: [
  #       {:call, {:append, ["APPEND", " ", ~S("Drafts"), "", "", " {", "2", "}"], "Hi", 15_000}, from1},
  #       {:call, :logout, from2}
  #     ]})
  #     # sends "A005 APPEND \"Drafts\" {2}", returns the state with
  #     # literal: "Hi" and pending: [{:call, :logout, from2}]
  defp release_pending(%{pending: pending} = state),
    do: Enum.reduce(pending, %{state | pending: []}, &replay/2)

  # Runs one held request as if it had just arrived, replying directly for
  # calls answered at once and returning the new state:
  #
  #     replay({:call, :email_count, from}, state)
  #     # replies state.exists to from, returns state
  #
  #     replay({:call, :expunge, from}, state)
  #     # sends "A005 EXPUNGE", returns the state with EXPUNGE in cmd_map
  defp replay({:call, request, from}, state) do
    case handle_call(request, from, state) do
      {:noreply, state} ->
        state

      {:reply, reply, state} ->
        GenServer.reply(from, reply)

        state
    end
  end

  defp replay({:cast, request}, state) do
    {:noreply, state} = handle_cast(request, state)

    state
  end

  # Drops the literal of an APPEND once sent or rejected, and its timeout:
  #
  #     clear_literal(%{state | literal: "Hi", literal_wait: {"A002", ref, timer, 15_000}})
  #     #=> %{state | literal: nil, literal_wait: nil}
  defp clear_literal(%{literal_wait: {_cmd_tag, _ref, timer, _ask_timeout}} = state) do
    Process.cancel_timer(timer)

    %{state | literal: nil, literal_wait: nil}
  end

  defp remove_command_from_state(%{cmd_map: cmd_map} = state, cmd_tag),
    do: %{state | cmd_map: Map.delete(cmd_map, cmd_tag)}

  defp send_command(
         caller,
         message,
         %{socket: socket, cmd_number: cmd_number, cmd_map: cmd_map, mode: mode} = state
       ) do
    cmd_tag = cmd_tag(cmd_number)
    command = hd(List.wrap(message))
    message = uid_command(message, mode)
    :ok = Socket.send(socket, [cmd_tag, " ", message, "\r\n"])

    %{
      state
      | cmd_number: increment_command_number(cmd_number),
        cmd_map: Map.put_new(cmd_map, cmd_tag, %{command: hd(List.wrap(command)), caller: caller})
    }
  end

  # The tag of a command by its number:
  #
  #     cmd_tag(7)
  #     #=> "A007"
  defp cmd_tag(cmd_number), do: "A#{String.pad_leading(Integer.to_string(cmd_number), 3, "0")}"

  defp uid_command([command | _] = message, :uid)
       when command in ["FETCH", "SEARCH", "STORE", "COPY"] do
    ["UID " | message]
  end

  defp uid_command(message, _mode), do: message

  defp increment_command_number(999), do: 1
  defp increment_command_number(number), do: number + 1

  defp fetch_all_data(bytes_required, bytes_read, acc, _state) when bytes_read > bytes_required,
    do: :erlang.iolist_to_binary(Enum.reverse(acc))

  defp fetch_all_data(bytes, bytes, acc, state),
    do: :erlang.iolist_to_binary(Enum.reverse([get_next_line(state) | acc]))

  defp fetch_all_data(bytes_required, bytes_read, acc, state) do
    line = get_next_line(state)
    fetch_all_data(bytes_required, bytes_read + byte_size(line), [line | acc], state)
  end

  defp get_next_line(%{debug: debug}) do
    receive do
      {:ssl, _socket, data} ->
        if debug, do: IO.write(["> [ssl] ", data])
        data

      {:tcp, _socket, data} ->
        if debug, do: IO.write(["> [tcp] ", data])
        data
    end
  end

  defp send_reply(caller, msg, state) do
    GenServer.reply(caller, {:ok, msg})
    {:noreply, state}
  end

  defp send_error(caller, err_msg, state) do
    GenServer.reply(caller, {:error, trim(err_msg)})
    {:noreply, state}
  end

  defp parse_mailbox({"INBOX", msg}),
    do: parse_mailbox({:inbox, msg})

  defp parse_mailbox({name, <<"[READ-ONLY]", _rest::binary>>}),
    do: {name, :r}

  defp parse_mailbox({name, <<"[READ-WRITE]", _rest::binary>>}),
    do: {name, :rw}

  defp parse_capability(string) do
    [list | _] = String.split(trim(string), "]", parts: 2)
    String.split(list, " ")
  end

  if function_exported?(String, :trim, 1) do
    defp trim(string), do: String.trim(string)
  else
    defp trim(string), do: String.strip(string)
  end

  defp parse_quota_roots(rest, acc) do
    case String.trim_leading(rest, " ") do
      "" ->
        Enum.reverse(acc)

      <<"\r\n", _::binary>> ->
        Enum.reverse(acc)

      rest ->
        {root, rest} = parse_string(rest)

        parse_quota_roots(rest, [root | acc])
    end
  end

  defp quota_resources([name, usage, limit | tail], acc) do
    acc =
      Map.put(acc, String.upcase(name), {String.to_integer(usage), String.to_integer(limit)})

    quota_resources(tail, acc)
  end

  defp quota_resources(_, acc), do: acc

  defp flatten_fetch_results([]), do: []

  defp flatten_fetch_results([{id, result}, {id, result2} | rest]) do
    [{id, Map.merge(result, result2)} | flatten_fetch_results(rest)]
  end

  defp flatten_fetch_results([head | tail]) do
    [head | flatten_fetch_results(tail)]
  end
end

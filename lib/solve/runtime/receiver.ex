defmodule Solve.Runtime.Receiver do
  @moduledoc false

  alias Solve.Runtime.Manager

  # A normal GenServer has already removed a message by the time handle_info
  # runs. This OTP special process selects directly from the manager mailbox
  # while retaining the gen_call, gen_cast and system protocols.
  def start_link(app, token), do: :proc_lib.start_link(__MODULE__, :init, [app, token])

  def init(app, token) do
    Process.flag(:trap_exit, true)
    :proc_lib.init_ack(app, {:ok, self()})
    loop(%{app: app, token: token}, [])
  end

  def system_continue(_parent, debug, s), do: loop(s, debug)
  @spec system_terminate(term(), pid(), term(), map()) :: no_return()
  def system_terminate(reason, _parent, _debug, s), do: stop(reason, s)
  def system_code_change(s, _, _, _), do: {:ok, s}

  defp loop(%{app: parent} = s, debug) do
    case next(s) do
      {:system, from, request} ->
        :sys.handle_system_msg(request, from, parent, __MODULE__, debug, s)

      {:EXIT, ^parent, reason} ->
        stop(reason, s)

      message ->
        continue(handle_message(message, s), debug)
    end
  end

  defguardp wire(m, token)
            when is_tuple(m) and tuple_size(m) == 5 and elem(m, 0) == :wire and
                   elem(m, 1) == token

  defguardp row(m, token)
            when is_tuple(m) and tuple_size(m) == 6 and elem(m, 0) == :row and elem(m, 1) == token

  defguardp event(m)
            when is_tuple(m) and (elem(m, 0) == :solve_event or elem(m, 0) == :"$gen_cast")

  defguardp fence(m)
            when is_tuple(m) and tuple_size(m) == 3 and elem(m, 0) == :"$gen_call" and
                   elem(m, 2) == :await_inputs

  # During startup accept one seed per source, leaving later changes in
  # the mailbox until every input has resolved. A missing direct row value
  # holds only the remaining messages from that collection's manager.
  defp next(%{phase: :idle, inputs: inputs, upstream: upstream, token: token})
       when map_size(inputs) < map_size(upstream) do
    except(token, inputs)
  end

  defp next(%{phase: :idle, markers: markers, token: token}) when map_size(markers) > 0,
    do: except(token, markers)

  # A late row can complete an earlier marker and trigger a new lifecycle
  # decision. Leave both inputs and events in the mailbox during transitions
  # so a later event cannot jump ahead of a closing or replacing input.
  defp next(%{phase: phase, token: token}) when phase != :idle do
    receive do
      msg
      when not wire(msg, token) and not row(msg, token) and not event(msg) and not fence(msg) ->
        msg
    end
  end

  # The normal live path is an ordinary FIFO receive.
  defp next(_) do
    receive do
      message -> message
    end
  end

  defp except(token, blocked) do
    receive do
      {:wire, ^token, _, source, _} = msg when not is_map_key(blocked, source) -> msg
      msg when not wire(msg, token) and not fence(msg) -> msg
    end
  end

  # A lifecycle callback can exit before dispatch returns a stop tuple. Links
  # alone won't reap children on a normal exit or a worker trapping exits.
  defp handle_message(message, s) do
    dispatch(message, s)
  catch
    kind, reason ->
      Manager.terminate(reason, s)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp dispatch({:"$gen_call", from, call}, s) do
    case Manager.handle_call(call, from, s) do
      {:reply, reply, next} ->
        GenServer.reply(from, reply)
        {:noreply, next}

      other ->
        other
    end
  end

  defp dispatch({:"$gen_cast", cast}, s), do: Manager.handle_cast(cast, s)
  defp dispatch(message, s), do: Manager.handle_info(message, s)

  defp continue({:noreply, s}, debug), do: loop(s, debug)
  defp continue({:stop, reason, s}, _), do: stop(reason, s)

  defp stop(reason, s) do
    Manager.terminate(reason, s)
    exit(reason)
  end
end

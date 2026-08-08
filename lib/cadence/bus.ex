defmodule Cadence.Bus do
  @moduledoc """
  OTP `GenServer` managing a Linux HDMI CEC adapter (`/dev/cecN`).

  Claims a logical address (default `:playback`), runs an event-driven
  `POLLIN | POLLPRI` watcher for incoming frames and kernel events
  (`STATE_CHANGE`, `LOST_MSGS`), broadcasts frames and events to subscribers,
  and optionally auto-responds to standard CEC discovery queries
  (`Give OSD Name`, `Give Device Vendor ID`, `Give Device Power Status`,
  `Get CEC Version`, `Give Physical Address`).

  ## Subscriber Messages
    * `{:cadence, bus_pid, {:frame, %{frame: %Cadence.Frame{}, message: msg, from: role, to: role, rx_ts_ns: ts}}}`
    * `{:cadence, bus_pid, {:event, event_map}}`
  """

  use GenServer

  import Bitwise

  alias Cadence.{Adapter, Address, Frame, Message}

  @max_frames_per_turn 16
  @max_events_per_turn 64
  @max_hold_ms 60_000
  @default_scan_query_timeout_ms 600
  @default_scan_overall_timeout_ms 25_000

  @passive_modes [:monitor, :monitor_all, :none]
  @no_auto_respond_modes [:monitor, :monitor_all, :initiator, :none]

  defstruct [
    :adapter,
    :path,
    :mode,
    :osd_name,
    :device_type,
    :cec_version,
    :vendor_id,
    :power_status,
    :auto_respond,
    :physical_address,
    :logical_address,
    drain_scheduled: false,
    watch_halted: false,
    scan: nil,
    subscribers: %{}
  ]

  @doc """
  Returns a supervision child specification with an `:id` derived from
  `:name || :device || Cadence.Bus`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    id = Keyword.get(opts, :name) || Keyword.get(opts, :device) || __MODULE__

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a supervised `Cadence.Bus` process.

  ## Options
    * `:device` - CEC device path (default: `"/dev/cec0"`)
    * `:device_type` - `:playback` (default), `:tv`, `:recording`, `:tuner`, `:audio_system`, etc.
    * `:osd_name` - OSD name up to 14 printable ASCII chars (default: `"Cadence"`)
    * `:cec_version` - `:v2_0` (default), `:v1_4`, or `:v1_3a`
    * `:vendor_id` - 24-bit IEEE OUI (default: `0x000C03`)
    * `:power_status` - reported power status for auto-responses (default: `:on`)
    * `:auto_respond` - reply automatically to standard discovery queries (default: `true`;
      automatically disabled for `:monitor`, `:monitor_all`, `:initiator`, and `:none` modes)
    * `:mode` - `Cadence.Adapter.open/2` mode (default: `:initiator_follower`)
    * `:subscribers` - initial list of subscriber PIDs to register before event draining (default: `[]`)
    * `:name` - optional `GenServer` registered name
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    {gen_opts, bus_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, bus_opts, gen_opts)
  end

  @doc """
  Subscribes `pid` (default `self()`) to incoming CEC frames and kernel events.
  """
  @spec subscribe(GenServer.server(), pid()) :: :ok
  def subscribe(server, pid \\ self()) when is_pid(pid) do
    GenServer.call(server, {:subscribe, pid})
  end

  @doc """
  Unsubscribes `pid` (default `self()`) from bus notifications.
  """
  @spec unsubscribe(GenServer.server(), pid()) :: :ok
  def unsubscribe(server, pid \\ self()) when is_pid(pid) do
    GenServer.call(server, {:unsubscribe, pid})
  end

  @doc """
  Returns `{:ok, info_map}` describing the current bus state (path, capabilities,
  physical address, logical address, mode, power status, and connection state).
  """
  @spec info(GenServer.server()) :: {:ok, map()}
  def info(server), do: GenServer.call(server, :info)

  @doc """
  Updates the local power status reported by auto-responses to `Give Device Power Status`.
  """
  @spec set_power_status(GenServer.server(), Message.power_status()) :: :ok | {:error, term()}
  def set_power_status(server, status) do
    with {:ok, _byte} <- Message.encode_power_status(status) do
      GenServer.call(server, {:set_power_status, status})
    end
  end

  @doc """
  Sends a high-level `Cadence.Message` to `destination` (e.g. `:tv`, `:audio_system`, `:broadcast`, or `0..15`).

  Returns `{:ok, tx_result}` on acknowledged delivery (and expected reply when requested),
  or `{:error, :nack}`, `{:error, :timeout}`, `{:error, {:feature_abort, opcode, reason}}`,
  `{:error, {:tx_failed, status}}`, or low-level errno error tuples.
  """
  @spec send_message(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Message.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def send_message(server, destination, message, opts \\ [])

  def send_message(server, destination, message, opts) when is_list(opts) do
    with {:ok, dest_addr} <- Address.logical(destination),
         {:ok, reply_op} <- resolve_reply_opcode(message, opts),
         {:ok, tx_opts} <- Adapter.validate_transmit_opts(Keyword.put(opts, :reply, reply_op)),
         {:ok, frame} <- Message.encode(0, dest_addr, message) do
      call_timeout = max(10_000, tx_opts.timeout + 5_000)

      GenServer.call(
        server,
        {:send_frame, frame,
         [reply: tx_opts.reply, timeout: tx_opts.timeout, flags: tx_opts.flags]},
        call_timeout
      )
    end
  end

  def send_message(_server, _destination, _message, opts),
    do: {:error, {:invalid_options, opts}}

  @doc """
  Sends a CEC query command and returns `{:ok, decoded_reply_message}` or `{:error, reason}`.
  """
  @spec query(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Message.t(),
          keyword()
        ) ::
          {:ok, Message.t()} | {:error, term()}
  def query(server, destination, query_msg, opts \\ [])

  def query(server, destination, query_msg, opts) when is_list(opts) do
    with {:ok, reply_op} <- resolve_query_reply_opcode(query_msg, opts),
         {:ok, res} <-
           send_message(server, destination, query_msg, Keyword.put(opts, :reply, reply_op)) do
      case res.reply_message do
        nil -> {:error, :timeout}
        reply -> {:ok, reply}
      end
    end
  end

  def query(_server, _destination, _query_msg, opts), do: {:error, {:invalid_options, opts}}

  @doc """
  Queries a remote device's power status (default `:tv`).
  """
  @spec power_status(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, Message.power_status()} | {:error, term()}
  def power_status(server, destination \\ :tv, opts \\ []) do
    case query(server, destination, :give_device_power_status, opts) do
      {:ok, {:report_power_status, status}} -> {:ok, status}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, _} = err -> err
    end
  end

  @doc """
  Queries a remote device's OSD name (default `:tv`).
  """
  @spec osd_name(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def osd_name(server, destination \\ :tv, opts \\ []) do
    case query(server, destination, :give_osd_name, opts) do
      {:ok, {:set_osd_name, name}} -> {:ok, name}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, _} = err -> err
    end
  end

  @doc """
  Sends `Image View On` to wake the TV (`:tv`) and broadcasts `Active Source`.

  Returns `{:error, :disconnected}` when the adapter has no valid physical address.
  """
  @spec wake_and_activate(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def wake_and_activate(server, opts \\ [])

  def wake_and_activate(server, opts) when is_list(opts) do
    timeout = Keyword.get(opts, :timeout, 0)

    if is_integer(timeout) and timeout >= 0 do
      call_timeout = max(10_000, timeout + 5_000)
      GenServer.call(server, :wake_and_activate, call_timeout)
    else
      {:error, {:invalid_timeout, timeout}}
    end
  end

  def wake_and_activate(_server, opts), do: {:error, {:invalid_options, opts}}

  @doc """
  Sends `Standby` to `destination` (default `:tv`).
  """
  @spec standby(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def standby(server, destination \\ :tv, opts \\ []) do
    send_message(server, destination, :standby, opts)
  end

  @doc """
  Sends `User Control Pressed` (`0x44`) for `key` to `destination`.
  """
  @spec press_key(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Cadence.UIKey.key(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def press_key(server, destination, key, opts \\ []) do
    send_message(server, destination, {:user_control_pressed, key}, opts)
  end

  @doc """
  Sends `User Control Released` (`0x45`) to `destination`.
  """
  @spec release_key(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def release_key(server, destination, opts \\ []) do
    send_message(server, destination, :user_control_released, opts)
  end

  @doc """
  Sends a remote-control key press followed by `User Control Released`.

  ## Options
    * `:hold_ms` - optional hold duration in milliseconds between press and release
      (`0..60_000`, default: `0`). Holding sleeps in the caller process so the bus
      remains responsive to incoming frames and other callers.
  """
  @spec send_key(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Cadence.UIKey.key(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def send_key(server, destination, key, opts \\ [])

  def send_key(server, destination, key, opts) when is_list(opts) do
    {hold_ms, tx_opts} = Keyword.pop(opts, :hold_ms, 0)

    if is_integer(hold_ms) and hold_ms >= 0 and hold_ms <= @max_hold_ms do
      with {:ok, _press_res} <- press_key(server, destination, key, tx_opts) do
        if hold_ms > 0, do: Process.sleep(hold_ms)
        release_key(server, destination, tx_opts)
      end
    else
      {:error, {:invalid_hold_ms, hold_ms}}
    end
  end

  def send_key(_server, _destination, _key, opts), do: {:error, {:invalid_options, opts}}

  @doc """
  Convenience helper for `:volume_up` key press to `destination` (default `:audio_system`).
  """
  @spec volume_up(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def volume_up(server, destination \\ :audio_system, opts \\ []),
    do: send_key(server, destination, :volume_up, opts)

  @doc """
  Convenience helper for `:volume_down` key press to `destination` (default `:audio_system`).
  """
  @spec volume_down(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def volume_down(server, destination \\ :audio_system, opts \\ []),
    do: send_key(server, destination, :volume_down, opts)

  @doc """
  Convenience helper for `:mute` key press to `destination` (default `:audio_system`).
  """
  @spec mute(GenServer.server(), Address.logical() | Address.logical_name(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def mute(server, destination \\ :audio_system, opts \\ []),
    do: send_key(server, destination, :mute, opts)

  @doc """
  Scans logical addresses `0..14` for present CEC devices on the bus without
  blocking incoming frame delivery, auto-responses, or concurrent callers.

  ## Options
    * `:timeout` - per-query reply timeout in milliseconds (default: `600`)
    * `:overall_timeout` - overall scan deadline in milliseconds (default: `25_000`)
    * `:initiator` - optional logical address override for probing
  """
  @spec scan_topology(GenServer.server(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def scan_topology(server, opts \\ [])

  def scan_topology(server, opts) when is_list(opts) do
    with {:ok, scan_opts} <- validate_scan_opts(opts) do
      call_timeout = max(30_000, scan_opts.overall_timeout + 5_000)
      GenServer.call(server, {:scan_topology, scan_opts}, call_timeout)
    end
  end

  def scan_topology(_server, opts), do: {:error, {:invalid_options, opts}}

  @doc """
  Stops the bus cleanly and closes the underlying `/dev/cec*` adapter.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server), do: GenServer.stop(server)

  @doc false
  @spec interpret_tx_result(map(), boolean()) :: {:ok, map()} | {:error, term()}
  def interpret_tx_result(res, expect_reply?) do
    cond do
      res.tx_nacked and not res.tx_ok ->
        {:error, :nack}

      not res.tx_ok ->
        {:error, {:tx_failed, res.tx_status}}

      expect_reply? ->
        cond do
          match?({:feature_abort, _, _}, res.reply_message) ->
            {:feature_abort, orig_op, reason} = res.reply_message
            {:error, {:feature_abort, orig_op, reason}}

          :feature_abort in res.rx_status ->
            {:error, {:feature_abort, nil, :unknown}}

          res.rx_ok ->
            {:ok, res}

          :timeout in res.rx_status ->
            {:error, :timeout}

          true ->
            {:error, {:rx_failed, res.rx_status}}
        end

      true ->
        {:ok, res}
    end
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :device, "/dev/cec0")
    mode = Keyword.get(opts, :mode, :initiator_follower)
    device_type = Keyword.get(opts, :device_type, :playback)
    osd_raw = Keyword.get(opts, :osd_name, "Cadence")
    cec_version = Keyword.get(opts, :cec_version, :v2_0)
    vendor_id = Keyword.get(opts, :vendor_id, 0x000C03)
    power_status = Keyword.get(opts, :power_status, :on)
    initial_subs = Keyword.get(opts, :subscribers, [])

    auto_respond =
      if mode in @no_auto_respond_modes do
        false
      else
        Keyword.get(opts, :auto_respond, true)
      end

    with {:ok, _} <- Message.encode_power_status(power_status),
         {:ok, subscribers} <- init_subscribers(initial_subs),
         {:ok, osd_name} <- validate_init_osd(osd_raw),
         {:ok, adap} <- Adapter.open(path, mode: mode) do
      configure_result =
        if mode in @passive_modes do
          Adapter.logical_addresses(adap)
        else
          Adapter.configure(adap,
            device_type: device_type,
            osd_name: osd_name,
            cec_version: cec_version,
            vendor_id: vendor_id
          )
        end

      with {:ok, la_info} <- configure_result,
           {:ok, phys_addr} <- Adapter.physical_address(adap) do
        state = %__MODULE__{
          adapter: adap,
          path: path,
          mode: mode,
          osd_name: osd_name,
          device_type: device_type,
          cec_version: cec_version,
          vendor_id: vendor_id,
          power_status: power_status,
          auto_respond: auto_respond,
          physical_address: phys_addr,
          logical_address: pick_logical_address(la_info.log_addrs, nil),
          subscribers: subscribers
        }

        {state, more_events?} = drain_events_bounded(state, @max_events_per_turn)

        case Adapter.watch(adap) do
          :ok ->
            state = if more_events?, do: schedule_drain_more(state), else: state
            {:ok, state}

          {:error, reason} ->
            Adapter.close(adap)
            {:stop, reason}
        end
      else
        {:error, reason} ->
          Adapter.close(adap)
          {:stop, reason}
      end
    else
      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:subscribe, pid}, _from, state) do
    state =
      if Map.has_key?(state.subscribers, pid) do
        state
      else
        mon = Process.monitor(pid)
        %{state | subscribers: Map.put(state.subscribers, pid, mon)}
      end

    {:reply, :ok, state}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {mon, rest} ->
        Process.demonitor(mon, [:flush])
        {:reply, :ok, %{state | subscribers: rest}}
    end
  end

  def handle_call(:info, _from, state) do
    state = drain_pending_events(state)

    info = %{
      path: state.path,
      mode: state.mode,
      caps: state.adapter.caps,
      osd_name: state.osd_name,
      device_type: state.device_type,
      cec_version: state.cec_version,
      vendor_id: state.vendor_id,
      power_status: state.power_status,
      auto_respond: state.auto_respond,
      connected: state.physical_address != nil,
      physical_address: state.physical_address,
      physical_address_str: Address.format_physical(state.physical_address),
      logical_address: state.logical_address,
      logical_role:
        if(state.logical_address, do: Address.logical_name(state.logical_address), else: nil)
    }

    {:reply, {:ok, info}, state}
  end

  def handle_call({:set_power_status, status}, _from, state) do
    {:reply, :ok, %{state | power_status: status}}
  end

  def handle_call({:send_frame, %Frame{} = frame, tx_opts}, _from, state) do
    state = drain_pending_events(state)
    init_addr = state.logical_address || 15
    outbound = %Frame{frame | initiator: init_addr, raw: nil}
    expect_reply? = Keyword.get(tx_opts, :reply, 0) > 0

    res =
      case Adapter.transmit(state.adapter, outbound, tx_opts) do
        {:ok, tx_res} -> interpret_tx_result(tx_res, expect_reply?)
        {:error, _} = err -> err
      end

    {:reply, res, drain_pending_events(state)}
  end

  def handle_call(:wake_and_activate, _from, state) do
    state = drain_pending_events(state)

    if state.physical_address == nil do
      {:reply, {:error, :disconnected}, state}
    else
      init_addr = state.logical_address || 15

      with {:ok, _} <- send_and_interpret(state.adapter, init_addr, :tv, :image_view_on),
           {:ok, res} <-
             send_and_interpret(
               state.adapter,
               init_addr,
               :broadcast,
               {:active_source, state.physical_address}
             ) do
        {:reply, {:ok, res}, drain_pending_events(state)}
      else
        {:error, _} = err ->
          {:reply, err, drain_pending_events(state)}
      end
    end
  end

  def handle_call({:scan_topology, _scan_opts}, _from, %{scan: scan} = state) when scan != nil do
    {:reply, {:error, :scan_in_progress}, state}
  end

  def handle_call({:scan_topology, scan_opts}, from, state) do
    state = drain_pending_events(state)

    case Adapter.logical_addresses(state.adapter) do
      {:ok, %{log_addrs: own_addrs}} ->
        initiator =
          scan_opts.initiator || state.logical_address || pick_logical_address(own_addrs, 15)

        remaining_addrs = for addr <- 0..14, addr not in own_addrs, do: addr
        scan_ref = make_ref()
        deadline_ms = System.monotonic_time(:millisecond) + scan_opts.overall_timeout

        scan = %{
          ref: scan_ref,
          from: from,
          initiator: initiator,
          per_query_timeout: scan_opts.timeout,
          deadline_ms: deadline_ms,
          remaining_addrs: remaining_addrs,
          current_device: nil,
          remaining_queries: [],
          devices: []
        }

        send(self(), {:scan_step, scan_ref})
        {:noreply, %{state | scan: scan}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_info({:cadence_ready, ref, flags}, %{adapter: %{ref: ref}} = state) do
    {state, more_events?} = drain_events_bounded(state, @max_events_per_turn)
    {state, more_frames?} = drain_frames_bounded(state, @max_frames_per_turn)

    state =
      cond do
        :hup in flags ->
          %{state | watch_halted: true}

        more_events? or more_frames? ->
          schedule_drain_more(state)

        true ->
          _ = Adapter.arm_watch(state.adapter)
          state
      end

    {:noreply, state}
  end

  def handle_info(:cadence_drain_more, state) do
    state = %{state | drain_scheduled: false}
    {state, more_events?} = drain_events_bounded(state, @max_events_per_turn)
    {state, more_frames?} = drain_frames_bounded(state, @max_frames_per_turn)

    state =
      cond do
        state.watch_halted ->
          state

        more_events? or more_frames? ->
          schedule_drain_more(state)

        true ->
          _ = Adapter.arm_watch(state.adapter)
          state
      end

    {:noreply, state}
  end

  def handle_info({:scan_step, ref}, %{scan: %{ref: ref} = scan} = state) do
    remaining_ms = scan.deadline_ms - System.monotonic_time(:millisecond)

    cond do
      remaining_ms <= 0 ->
        GenServer.reply(scan.from, {:error, :timeout})
        {:noreply, %{state | scan: nil}}

      scan.current_device != nil and scan.remaining_queries != [] ->
        [{field, query_msg} | rest_queries] = scan.remaining_queries
        eff_timeout = min(scan.per_query_timeout, remaining_ms)

        val =
          query_scan_value(
            state.adapter,
            scan.initiator,
            scan.current_device.logical_address,
            query_msg,
            eff_timeout
          )

        updated_dev = Map.put(scan.current_device, field, val)

        next_scan =
          if rest_queries == [] do
            %{
              scan
              | current_device: nil,
                remaining_queries: [],
                devices: [updated_dev | scan.devices]
            }
          else
            %{scan | current_device: updated_dev, remaining_queries: rest_queries}
          end

        send(self(), {:scan_step, ref})
        {:noreply, %{state | scan: next_scan}}

      scan.remaining_addrs != [] ->
        [addr | rest_addrs] = scan.remaining_addrs

        case Adapter.poll(state.adapter, scan.initiator, addr) do
          {:ok, :present} ->
            dev = %{
              logical_address: addr,
              role: Address.logical_name(addr),
              osd_name: nil,
              vendor_id: nil,
              power_status: nil,
              cec_version: nil
            }

            queries = [
              {:osd_name, :give_osd_name},
              {:vendor_id, :give_device_vendor_id},
              {:power_status, :give_device_power_status},
              {:cec_version, :get_cec_version}
            ]

            next_scan = %{
              scan
              | remaining_addrs: rest_addrs,
                current_device: dev,
                remaining_queries: queries
            }

            send(self(), {:scan_step, ref})
            {:noreply, %{state | scan: next_scan}}

          {:ok, :absent} ->
            send(self(), {:scan_step, ref})
            {:noreply, %{state | scan: %{scan | remaining_addrs: rest_addrs}}}

          {:error, reason} when reason in [:closed, :enodev, :enonet] ->
            GenServer.reply(scan.from, {:error, reason})
            {:noreply, %{state | scan: nil}}

          {:error, _other} ->
            send(self(), {:scan_step, ref})
            {:noreply, %{state | scan: %{scan | remaining_addrs: rest_addrs}}}
        end

      true ->
        GenServer.reply(scan.from, {:ok, Enum.reverse(scan.devices)})
        {:noreply, %{state | scan: nil}}
    end
  end

  def handle_info({:DOWN, _mon, :process, pid, _reason}, state) do
    {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.scan != nil do
      GenServer.reply(state.scan.from, {:error, :closed})
    end

    if match?(%Adapter{}, state.adapter) do
      Adapter.close(state.adapter)
    end

    :ok
  end

  defp send_and_interpret(adapter, init_addr, dest, msg, opts \\ []) do
    expect_reply? = Keyword.get(opts, :reply, 0) > 0 or Keyword.get(opts, :expect_reply, false)

    case Adapter.send_message(adapter, init_addr, dest, msg, opts) do
      {:ok, res} -> interpret_tx_result(res, expect_reply?)
      {:error, _} = err -> err
    end
  end

  defp drain_pending_events(state) do
    {state, more?} = drain_events_bounded(state, @max_events_per_turn)
    if more? and not state.watch_halted, do: schedule_drain_more(state), else: state
  end

  defp schedule_drain_more(%{drain_scheduled: true} = state), do: state

  defp schedule_drain_more(state) do
    send(self(), :cadence_drain_more)
    %{state | drain_scheduled: true}
  end

  defp drain_events_bounded(state, max_events) do
    events = Adapter.dequeue_events(state.adapter, max_events: max_events)

    next_state =
      Enum.reduce(events, state, fn ev, acc ->
        broadcast(acc, {:cadence, self(), {:event, ev}})

        case ev do
          %{type: :state_change, physical_address: pa, log_addr_mask: mask} ->
            la =
              if mask == 0 do
                nil
              else
                case Adapter.logical_addresses(acc.adapter) do
                  {:ok, %{log_addrs: addrs}} -> pick_logical_address(addrs, nil)
                  _ -> pick_from_mask(mask)
                end
              end

            %{acc | physical_address: pa, logical_address: la}

          _ ->
            acc
        end
      end)

    {next_state, length(events) == max_events}
  end

  defp drain_frames_bounded(state, max_frames) do
    do_drain_frames(state, max_frames)
  end

  defp do_drain_frames(state, 0), do: {state, true}

  defp do_drain_frames(state, remaining) do
    case Adapter.receive_frame(state.adapter, 0) do
      {:ok, %{frame: %Frame{} = frame, message: msg, rx_ts_ns: ts}} ->
        payload = %{
          frame: frame,
          message: msg,
          from: Address.logical_name(frame.initiator),
          to: Address.logical_name(frame.destination),
          rx_ts_ns: ts
        }

        broadcast(state, {:cadence, self(), {:frame, payload}})
        if state.auto_respond, do: maybe_auto_respond(state, frame, msg)
        do_drain_frames(state, remaining - 1)

      {:error, :eagain} ->
        {state, false}

      {:error, _} ->
        {state, false}
    end
  end

  defp maybe_auto_respond(
         %{logical_address: la} = state,
         %Frame{initiator: src, destination: dest},
         msg
       )
       when is_integer(la) and la in 0..14 and dest == la and src != la do
    case msg do
      :give_physical_address when state.physical_address != nil ->
        primary_type =
          case state.device_type do
            [first | _] -> first
            single -> single
          end

        Adapter.send_message(
          state.adapter,
          la,
          :broadcast,
          {:report_physical_address, state.physical_address, primary_type}
        )

      :give_device_vendor_id ->
        Adapter.send_message(
          state.adapter,
          la,
          :broadcast,
          {:device_vendor_id, state.vendor_id}
        )

      :give_osd_name when src != 15 ->
        Adapter.send_message(
          state.adapter,
          la,
          src,
          {:set_osd_name, state.osd_name}
        )

      :give_device_power_status when src != 15 ->
        Adapter.send_message(
          state.adapter,
          la,
          src,
          {:report_power_status, state.power_status}
        )

      :get_cec_version when src != 15 ->
        Adapter.send_message(
          state.adapter,
          la,
          src,
          {:cec_version, state.cec_version}
        )

      _ ->
        :ok
    end
  end

  defp maybe_auto_respond(_state, _frame, _msg), do: :ok

  defp broadcast(%{subscribers: subs}, payload) do
    Enum.each(Map.keys(subs), &send(&1, payload))
  end

  defp query_scan_value(adap, init, dest, query, timeout) do
    case Adapter.send_message(adap, init, dest, query, expect_reply: true, timeout: timeout) do
      {:ok, %{rx_ok: true, reply_message: {:set_osd_name, name}}} -> name
      {:ok, %{rx_ok: true, reply_message: {:device_vendor_id, oui}}} -> oui
      {:ok, %{rx_ok: true, reply_message: {:report_power_status, st}}} -> st
      {:ok, %{rx_ok: true, reply_message: {:cec_version, ver}}} -> ver
      _ -> nil
    end
  end

  defp init_subscribers(pids) when is_list(pids) do
    Enum.reduce_while(pids, {:ok, %{}}, fn
      pid, {:ok, acc} when is_pid(pid) ->
        if Map.has_key?(acc, pid) do
          {:cont, {:ok, acc}}
        else
          {:cont, {:ok, Map.put(acc, pid, Process.monitor(pid))}}
        end

      other, _acc ->
        {:halt, {:error, {:invalid_subscriber, other}}}
    end)
  end

  defp init_subscribers(other), do: {:error, {:invalid_subscribers, other}}

  defp validate_init_osd(name) when is_binary(name), do: {:ok, Message.sanitize_osd_name(name)}
  defp validate_init_osd(other), do: {:error, {:invalid_osd_name, other}}

  defp resolve_reply_opcode(msg, opts) do
    cond do
      Keyword.has_key?(opts, :reply) ->
        case Keyword.get(opts, :reply) do
          op when is_integer(op) and op in 0..255 -> {:ok, op}
          other -> {:error, {:invalid_reply_opcode, other}}
        end

      Keyword.has_key?(opts, :expect_reply) ->
        case Keyword.get(opts, :expect_reply) do
          true -> {:ok, Message.expected_reply_opcode(msg)}
          false -> {:ok, 0}
          other -> {:error, {:invalid_option, :expect_reply, other}}
        end

      true ->
        {:ok, 0}
    end
  end

  defp resolve_query_reply_opcode(query_msg, opts) do
    case Keyword.fetch(opts, :reply) do
      {:ok, op} when is_integer(op) and op in 1..255 ->
        {:ok, op}

      {:ok, other} ->
        {:error, {:invalid_reply_opcode, other}}

      :error ->
        case Message.expected_reply_opcode(query_msg) do
          0 -> {:error, {:no_expected_reply, query_msg}}
          op -> {:ok, op}
        end
    end
  end

  defp validate_scan_opts(opts) do
    timeout = Keyword.get(opts, :timeout, @default_scan_query_timeout_ms)
    overall = Keyword.get(opts, :overall_timeout, @default_scan_overall_timeout_ms)

    with :ok <- validate_pos_int(timeout, :invalid_timeout),
         :ok <- validate_pos_int(overall, :invalid_overall_timeout),
         {:ok, init} <- validate_optional_initiator(opts) do
      {:ok, %{timeout: timeout, overall_timeout: overall, initiator: init}}
    end
  end

  defp validate_pos_int(val, _tag) when is_integer(val) and val > 0 and val <= 0xFFFFFFFF, do: :ok
  defp validate_pos_int(val, tag), do: {:error, {tag, val}}

  defp validate_optional_initiator(opts) do
    case Keyword.fetch(opts, :initiator) do
      {:ok, init} -> Address.logical(init)
      :error -> {:ok, nil}
    end
  end

  @doc false
  def pick_logical_address(addrs, fallback) when is_list(addrs) do
    Enum.find(addrs, fallback, &(is_integer(&1) and &1 >= 0 and &1 <= 15))
  end

  defp pick_from_mask(mask) when is_integer(mask) and mask > 0 do
    Enum.find(0..15, nil, fn bit -> (mask &&& 1 <<< bit) != 0 end)
  end

  defp pick_from_mask(_), do: nil
end

defmodule Cadence.Bus do
  @moduledoc """
  OTP `GenServer` managing a Linux HDMI CEC adapter (`/dev/cecN`).

  Claims a logical address (default `:playback`), arms `enif_select` for
  zero-polling incoming frame dispatch, broadcasts received frames and events to
  subscribers, and optionally auto-responds to standard CEC discovery queries
  (`Give OSD Name`, `Give Device Vendor ID`, `Give Device Power Status`,
  `Get CEC Version`, `Give Physical Address`).

  ## Subscriber Messages
    * `{:cadence_frame, %Cadence.Frame{}, decoded_message}`
    * `{:cadence_event, event_map}`
  """

  use GenServer

  alias Cadence.{Adapter, Address, Frame, Message}

  defstruct [
    :adapter,
    :path,
    :osd_name,
    :device_type,
    :cec_version,
    :vendor_id,
    :power_status,
    :auto_respond,
    :physical_address,
    :logical_address,
    subscribers: %{}
  ]

  @doc """
  Starts a supervised `Cadence.Bus` process.

  ## Options
    * `:device` - CEC device path (default: `"/dev/cec0"`)
    * `:device_type` - `:playback` (default), `:tv`, `:recording`, `:tuner`, `:audio_system`, etc.
    * `:osd_name` - OSD name up to 14 ASCII chars (default: `"Cadence"`)
    * `:cec_version` - `:v2_0` (default), `:v1_4`, or `:v1_3a`
    * `:vendor_id` - 24-bit IEEE OUI (default: `0x000C03`)
    * `:power_status` - reported power status for auto-responses (default: `:on`)
    * `:auto_respond` - reply automatically to standard discovery queries (default: `true`)
    * `:mode` - `Cadence.Adapter.open/2` mode (default: `:initiator_follower`)
    * `:name` - optional `GenServer` registered name
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gen_opts, bus_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, bus_opts, gen_opts)
  end

  @doc """
  Subscribes `pid` (default `self()`) to incoming CEC frames and kernel events.
  """
  @spec subscribe(GenServer.server(), pid()) :: :ok
  def subscribe(server, pid \\ self()), do: GenServer.call(server, {:subscribe, pid})

  @doc """
  Unsubscribes `pid` (default `self()`) from bus notifications.
  """
  @spec unsubscribe(GenServer.server(), pid()) :: :ok
  def unsubscribe(server, pid \\ self()), do: GenServer.call(server, {:unsubscribe, pid})

  @doc """
  Returns the current bus state (path, capabilities, physical address, logical address).
  """
  @spec info(GenServer.server()) :: map()
  def info(server), do: GenServer.call(server, :info)

  @doc """
  Sends a high-level `Cadence.Message` to `destination` (e.g. `:tv`, `:audio_system`, `:broadcast`, or `0..15`).
  """
  @spec send_message(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Message.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def send_message(server, destination, message, opts \\ []) do
    GenServer.call(server, {:send_message, destination, message, opts}, 10_000)
  end

  @doc """
  Sends `Image View On` to wake the TV (`:tv`) and broadcasts `Active Source`.
  """
  @spec wake_and_activate(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def wake_and_activate(server) do
    GenServer.call(server, :wake_and_activate, 10_000)
  end

  @doc """
  Sends `Standby` to `destination` (default `:tv`).
  """
  @spec standby(GenServer.server(), Address.logical() | Address.logical_name()) ::
          {:ok, map()} | {:error, term()}
  def standby(server, destination \\ :tv), do: send_message(server, destination, :standby)

  @doc """
  Sends a remote-control key press followed immediately by `User Control Released`.
  """
  @spec send_key(
          GenServer.server(),
          Address.logical() | Address.logical_name(),
          Cadence.UIKey.key()
        ) ::
          {:ok, map()} | {:error, term()}
  def send_key(server, destination, key) do
    GenServer.call(server, {:send_key, destination, key}, 10_000)
  end

  @doc """
  Convenience helper for `:volume_up` key press to `destination` (default `:audio_system`).
  """
  @spec volume_up(GenServer.server(), Address.logical() | Address.logical_name()) ::
          {:ok, map()} | {:error, term()}
  def volume_up(server, destination \\ :audio_system),
    do: send_key(server, destination, :volume_up)

  @doc """
  Convenience helper for `:volume_down` key press to `destination` (default `:audio_system`).
  """
  @spec volume_down(GenServer.server(), Address.logical() | Address.logical_name()) ::
          {:ok, map()} | {:error, term()}
  def volume_down(server, destination \\ :audio_system),
    do: send_key(server, destination, :volume_down)

  @doc """
  Convenience helper for `:mute` key press to `destination` (default `:audio_system`).
  """
  @spec mute(GenServer.server(), Address.logical() | Address.logical_name()) ::
          {:ok, map()} | {:error, term()}
  def mute(server, destination \\ :audio_system), do: send_key(server, destination, :mute)

  @doc """
  Scans logical addresses `0..14` for present CEC devices on the bus.
  """
  @spec scan_topology(GenServer.server(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def scan_topology(server, opts \\ []),
    do: GenServer.call(server, {:scan_topology, opts}, 30_000)

  @doc """
  Stops the bus cleanly and closes the underlying `/dev/cec*` adapter.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server), do: GenServer.stop(server)

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :device, "/dev/cec0")
    mode = Keyword.get(opts, :mode, :initiator_follower)
    device_type = Keyword.get(opts, :device_type, :playback)
    osd_name = Keyword.get(opts, :osd_name, "Cadence")
    cec_version = Keyword.get(opts, :cec_version, :v2_0)
    vendor_id = Keyword.get(opts, :vendor_id, 0x000C03)
    power_status = Keyword.get(opts, :power_status, :on)
    auto_respond = Keyword.get(opts, :auto_respond, true)

    case Adapter.open(path, mode: mode) do
      {:ok, adap} ->
        with {:ok, la_info} <-
               Adapter.configure(adap,
                 device_type: device_type,
                 osd_name: osd_name,
                 cec_version: cec_version,
                 vendor_id: vendor_id
               ),
             {:ok, phys_addr} <- Adapter.physical_address(adap),
             :ok <- Adapter.select_read(adap) do
          state =
            %__MODULE__{
              adapter: adap,
              path: path,
              osd_name: osd_name,
              device_type: device_type,
              cec_version: cec_version,
              vendor_id: vendor_id,
              power_status: power_status,
              auto_respond: auto_respond,
              physical_address: phys_addr,
              logical_address: pick_logical_address(la_info.log_addrs)
            }
            |> drain_events()

          {:ok, state}
        else
          {:error, reason} ->
            Adapter.close(adap)
            {:stop, reason}
        end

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
    state = drain_events(state)

    info = %{
      path: state.path,
      caps: state.adapter.caps,
      osd_name: state.osd_name,
      device_type: state.device_type,
      physical_address: state.physical_address,
      physical_address_str: Address.format_physical(state.physical_address),
      logical_address: state.logical_address,
      logical_role: Address.logical_name(state.logical_address)
    }

    {:reply, info, state}
  end

  def handle_call({:send_message, dest, msg, opts}, _from, state) do
    res = Adapter.send_message(state.adapter, state.logical_address, dest, msg, opts)
    {:reply, res, drain_events(state)}
  end

  def handle_call(:wake_and_activate, _from, state) do
    state = drain_events(state)

    with {:ok, _} <-
           Adapter.send_message(state.adapter, state.logical_address, :tv, :image_view_on),
         {:ok, res} <-
           Adapter.send_message(
             state.adapter,
             state.logical_address,
             :broadcast,
             {:active_source, state.physical_address}
           ) do
      {:reply, {:ok, res}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:send_key, dest, key}, _from, state) do
    with {:ok, _} <-
           Adapter.send_message(
             state.adapter,
             state.logical_address,
             dest,
             {:user_control_pressed, key}
           ),
         {:ok, res} <-
           Adapter.send_message(
             state.adapter,
             state.logical_address,
             dest,
             :user_control_released
           ) do
      {:reply, {:ok, res}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:scan_topology, opts}, _from, state) do
    res =
      Adapter.scan_topology(
        state.adapter,
        Keyword.put_new(opts, :initiator, state.logical_address)
      )

    {:reply, res, drain_events(state)}
  end

  @impl true
  def handle_info(
        {:select, ref, :cadence_cec_read, :ready_input},
        %{adapter: %{ref: ref}} = state
      ) do
    state =
      state
      |> drain_events()
      |> drain_frames()

    _ = Adapter.select_read(state.adapter)
    {:noreply, state}
  end

  def handle_info({:DOWN, _mon, :process, pid, _reason}, state) do
    {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{adapter: %Adapter{} = adap}) do
    Adapter.close(adap)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp drain_events(state) do
    state.adapter
    |> Adapter.dequeue_events()
    |> Enum.reduce(state, fn ev, acc ->
      broadcast(acc, {:cadence_event, ev})

      case ev do
        %{type: :state_change, physical_address: pa} ->
          la =
            case Adapter.logical_addresses(acc.adapter) do
              {:ok, %{log_addrs: addrs}} -> pick_logical_address(addrs, acc.logical_address)
              _ -> acc.logical_address
            end

          %{acc | physical_address: pa, logical_address: la}

        _ ->
          acc
      end
    end)
  end

  defp drain_frames(state) do
    case Adapter.receive_frame(state.adapter, 0) do
      {:ok, %{frame: %Frame{} = frame, message: msg}} ->
        broadcast(state, {:cadence_frame, frame, msg})
        if state.auto_respond, do: maybe_auto_respond(state, frame, msg)
        drain_frames(state)

      {:error, :eagain} ->
        state

      {:error, _} ->
        state
    end
  end

  defp maybe_auto_respond(state, %Frame{initiator: src}, msg) when src != 15 do
    case msg do
      :give_osd_name ->
        Adapter.send_message(
          state.adapter,
          state.logical_address,
          src,
          {:set_osd_name, state.osd_name}
        )

      :give_device_vendor_id ->
        Adapter.send_message(
          state.adapter,
          state.logical_address,
          :broadcast,
          {:device_vendor_id, state.vendor_id}
        )

      :give_device_power_status ->
        Adapter.send_message(
          state.adapter,
          state.logical_address,
          src,
          {:report_power_status, state.power_status}
        )

      :get_cec_version ->
        Adapter.send_message(
          state.adapter,
          state.logical_address,
          src,
          {:cec_version, state.cec_version}
        )

      :give_physical_address when state.physical_address != nil ->
        Adapter.send_message(
          state.adapter,
          state.logical_address,
          :broadcast,
          {:report_physical_address, state.physical_address, state.device_type}
        )

      _ ->
        :ok
    end
  end

  defp maybe_auto_respond(_state, _frame, _msg), do: :ok

  defp broadcast(%{subscribers: subs}, payload) do
    Enum.each(Map.keys(subs), &send(&1, payload))
  end

  defp pick_logical_address(addrs, fallback \\ 15) do
    Enum.find(addrs, fallback, &(is_integer(&1) and &1 >= 0 and &1 <= 15))
  end
end

defmodule Cadence.Adapter do
  @moduledoc """
  Low-level handle to an open Linux HDMI CEC adapter (`/dev/cecN`).

  Wraps the underlying `<linux/cec.h>` NIF resource for capability inspection,
  physical/logical address configuration, frame transmission/reception, topology
  scanning, and `enif_select` asynchronous read readiness.
  """

  import Bitwise

  alias Cadence.{Address, Frame, Message, NIF}

  @mode_initiator 0x01
  @mode_excl_initiator 0x02
  @mode_follower 0x10
  @mode_excl_follower 0x20
  @mode_excl_follower_passthru 0x30
  @mode_monitor 0xE0
  @mode_monitor_all 0xF0

  @cap_bits [
    {0x001, :phys_addr},
    {0x002, :log_addrs},
    {0x004, :transmit},
    {0x008, :passthrough},
    {0x010, :rc},
    {0x020, :monitor_all},
    {0x040, :needs_hpd},
    {0x080, :monitor_pin},
    {0x100, :connector_info}
  ]

  @tx_status_bits [
    {0x01, :ok},
    {0x02, :arb_lost},
    {0x04, :nack},
    {0x08, :low_drive},
    {0x10, :error},
    {0x20, :max_retries},
    {0x40, :aborted},
    {0x80, :timeout}
  ]

  @rx_status_bits [
    {0x01, :ok},
    {0x02, :timeout},
    {0x04, :feature_abort},
    {0x08, :aborted}
  ]

  @device_profiles %{
    tv: {0, 0, 0x80},
    recording: {1, 1, 0x40},
    tuner: {3, 2, 0x20},
    playback: {4, 3, 0x10},
    audio_system: {5, 4, 0x08},
    specific: {7, 5, 0x04},
    unregistered: {7, 6, 0x00}
  }

  @cec_version_codes %{
    v1_3a: 4,
    v1_4: 5,
    v2_0: 6
  }

  @flag_allow_unreg_fallback 0x01
  @flag_allow_rc_passthru 0x02
  @default_vendor_id 0x000C03

  @enforce_keys [:ref, :path, :caps]
  defstruct [:ref, :path, :caps]

  @type mode ::
          :initiator_follower
          | :initiator
          | :exclusive
          | :exclusive_passthru
          | :monitor
          | :monitor_all
          | :none
          | non_neg_integer()

  @type t :: %__MODULE__{
          ref: reference(),
          path: String.t(),
          caps: map()
        }

  @doc """
  Opens a Linux CEC adapter device node (default `"/dev/cec0"`).

  ## Options
    * `:mode` - initial `CEC_S_MODE` mode (default: `:initiator_follower`).
      Pass `:none` to skip `CEC_S_MODE`, `:initiator` for send-only, or `:monitor`
      to passively observe bus traffic.
  """
  @spec open(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(path \\ "/dev/cec0", opts \\ []) when is_binary(path) do
    if NIF.loaded?() do
      mode_val = encode_mode(Keyword.get(opts, :mode, :initiator_follower))

      case NIF.adapter_open(path, mode_val) do
        {:ok, {ref, raw_caps}} ->
          {:ok, %__MODULE__{ref: ref, path: path, caps: decode_caps(raw_caps)}}

        {:error, _} = err ->
          err
      end
    else
      {:error, :nif_not_loaded}
    end
  end

  @doc """
  Closes the CEC adapter explicitly. Safe to call multiple times.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{ref: ref}), do: NIF.adapter_close(ref)

  @doc """
  Queries adapter capabilities (`CEC_ADAP_G_CAPS`).
  """
  @spec capabilities(t()) :: {:ok, map()} | {:error, term()}
  def capabilities(%__MODULE__{ref: ref}) do
    case NIF.adapter_caps(ref) do
      {:ok, raw} -> {:ok, decode_caps(raw)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Reads the current adapter mode (`CEC_G_MODE`).
  """
  @spec mode(t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def mode(%__MODULE__{ref: ref}) do
    NIF.adapter_get_mode(ref)
  end

  @doc """
  Updates the adapter mode via `CEC_S_MODE`.
  """
  @spec set_mode(t(), mode()) :: :ok | {:error, term()}
  def set_mode(%__MODULE__{ref: ref}, mode) do
    NIF.adapter_set_mode(ref, encode_mode(mode))
  end

  @doc """
  Reads the adapter's current physical address (`CEC_ADAP_G_PHYS_ADDR`).
  Returns `{:ok, {a, b, c, d}}` or `{:ok, nil}` when disconnected (`0xFFFF`).
  """
  @spec physical_address(t()) :: {:ok, Address.physical() | nil} | {:error, term()}
  def physical_address(%__MODULE__{ref: ref}) do
    case NIF.adapter_get_phys_addr(ref) do
      {:ok, pa} -> {:ok, Address.decode_physical(pa)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Sets the physical address on adapters supporting `CEC_CAP_PHYS_ADDR`.
  """
  @spec set_physical_address(t(), Address.physical() | String.t() | non_neg_integer() | nil) ::
          :ok | {:error, term()}
  def set_physical_address(%__MODULE__{ref: ref}, pa) do
    NIF.adapter_set_phys_addr(ref, Address.encode_physical(pa))
  end

  @doc """
  Reads currently configured logical addresses (`CEC_ADAP_G_LOG_ADDRS`).
  """
  @spec logical_addresses(t()) :: {:ok, map()} | {:error, term()}
  def logical_addresses(%__MODULE__{ref: ref}) do
    NIF.adapter_get_log_addrs(ref)
  end

  @doc """
  Queries DRM connector info associated with this CEC adapter (`CEC_ADAP_G_CONNECTOR_INFO`).
  """
  @spec connector_info(t()) :: {:ok, map()} | {:error, term()}
  def connector_info(%__MODULE__{ref: ref}) do
    NIF.adapter_get_connector_info(ref)
  end

  @doc """
  Configures and claims logical address(es) on the CEC bus (`CEC_ADAP_S_LOG_ADDRS`).

  ## Options
    * `:device_type` - `:playback` (default), `:tv`, `:recording`, `:tuner`, `:audio_system`,
      `:specific`, `:unregistered`, or a list of device types
    * `:osd_name` - up to 14-byte ASCII OSD name (default: `"Cadence"`)
    * `:cec_version` - `:v2_0` (default), `:v1_4`, or `:v1_3a`
    * `:vendor_id` - 24-bit IEEE OUI (default: `0x000C03` HDMI)
    * `:allow_rc_passthru` - allow remote control passthrough (default: `true`)
    * `:allow_unreg_fallback` - fall back to unregistered LA 15 if bus full (default: `false`)
    * `:clear_existing` - clear previously claimed logical addresses automatically when
      `CEC_ADAP_S_LOG_ADDRS` returns `:ebusy` (default: `true`)
  """
  @spec configure(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def configure(%__MODULE__{ref: ref} = adap, opts \\ []) do
    types =
      case Keyword.get(opts, :device_type, :playback) do
        list when is_list(list) -> list
        single -> [single]
      end

    osd_name = Keyword.get(opts, :osd_name, "Cadence")
    cec_ver = Map.get(@cec_version_codes, Keyword.get(opts, :cec_version, :v2_0), 6)
    vendor_id = Keyword.get(opts, :vendor_id, @default_vendor_id)
    clear_existing = Keyword.get(opts, :clear_existing, true)

    flags =
      0
      |> maybe_bit(Keyword.get(opts, :allow_unreg_fallback, false), @flag_allow_unreg_fallback)
      |> maybe_bit(Keyword.get(opts, :allow_rc_passthru, true), @flag_allow_rc_passthru)

    entries =
      Enum.map(types, fn dt ->
        case Map.fetch(@device_profiles, dt) do
          {:ok, tuple} -> tuple
          :error -> raise ArgumentError, "unknown CEC device type: #{inspect(dt)}"
        end
      end)

    case NIF.adapter_set_log_addrs(ref, cec_ver, vendor_id, flags, osd_name, entries) do
      {:error, :ebusy} when clear_existing ->
        with {:ok, _} <- clear_logical_addresses(adap) do
          NIF.adapter_set_log_addrs(ref, cec_ver, vendor_id, flags, osd_name, entries)
        end

      other ->
        other
    end
  end

  @doc """
  Releases all claimed logical addresses on the adapter.
  """
  @spec clear_logical_addresses(t()) :: {:ok, map()} | {:error, term()}
  def clear_logical_addresses(%__MODULE__{ref: ref}) do
    NIF.adapter_set_log_addrs(ref, 6, 0xFFFFFF, 0, "", [])
  end

  @doc """
  Transmits a `%Cadence.Frame{}` via `CEC_TRANSMIT`.

  ## Options
    * `:reply` - expected reply opcode byte (default: `0` = no wait for reply)
    * `:timeout` - reply wait timeout in milliseconds (default: `1000` when `:reply > 0`, else `0`)
    * `:flags` - raw `CEC_MSG_FL_*` flags (default: `0`)
  """
  @spec transmit(t(), Frame.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def transmit(%__MODULE__{ref: ref}, %Frame{} = frame, opts \\ []) do
    reply_op = Keyword.get(opts, :reply, 0)
    default_timeout = if reply_op > 0, do: 1_000, else: 0
    timeout_ms = Keyword.get(opts, :timeout, default_timeout)
    flags = Keyword.get(opts, :flags, 0)

    with {:ok, raw} <- Frame.encode(frame),
         {:ok, res} <- NIF.adapter_transmit(ref, raw, reply_op, timeout_ms, flags) do
      reply_frame =
        case res.reply do
          bin when is_binary(bin) ->
            case Frame.decode(bin) do
              {:ok, f} -> f
              _ -> nil
            end

          _ ->
            nil
        end

      {:ok,
       %{
         sequence: res.sequence,
         tx_ok?: (res.tx_status &&& 0x01) != 0,
         tx_nacked?: (res.tx_status &&& 0x04) != 0,
         tx_status: decode_bits(res.tx_status, @tx_status_bits),
         rx_ok?: (res.rx_status &&& 0x01) != 0,
         rx_status: decode_bits(res.rx_status, @rx_status_bits),
         tx_ts_ns: res.tx_ts_ns,
         rx_ts_ns: res.rx_ts_ns,
         tx_nack_cnt: res.tx_nack_cnt,
         reply_frame: reply_frame,
         reply_message: if(reply_frame, do: Message.decode(reply_frame), else: nil)
       }}
    end
  end

  @doc """
  Encodes and transmits a high-level `Cadence.Message` from `initiator` to `destination`.

  Pass `expect_reply: true` to automatically wait for the standard CEC reply opcode
  of query commands (such as `:give_device_power_status` or `:give_osd_name`).
  """
  @spec send_message(
          t(),
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name(),
          Message.t(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def send_message(%__MODULE__{} = adap, initiator, destination, msg, opts \\ []) do
    reply_op =
      cond do
        Keyword.has_key?(opts, :reply) -> Keyword.get(opts, :reply)
        Keyword.get(opts, :expect_reply, false) -> Message.expected_reply_opcode(msg)
        true -> 0
      end

    with {:ok, frame} <- Message.encode(initiator, destination, msg) do
      transmit(adap, frame, Keyword.put(opts, :reply, reply_op))
    end
  end

  @doc """
  Polls a target logical address (`0..14`) with a 1-byte CEC Poll frame.
  Returns `{:ok, :present}` when ACKed or `{:ok, :absent}` when NACKed.
  """
  @spec poll(
          t(),
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name()
        ) ::
          {:ok, :present | :absent} | {:error, term()}
  def poll(%__MODULE__{} = adap, initiator, destination) do
    frame = Frame.poll(initiator, destination)

    case transmit(adap, frame) do
      {:ok, %{tx_ok?: true}} -> {:ok, :present}
      {:ok, %{tx_nacked?: true}} -> {:ok, :absent}
      {:ok, other} -> {:error, {:poll_failed, other.tx_status}}
      {:error, _} = err -> err
    end
  end

  @doc """
  Scans logical addresses `0..14` on the CEC bus and queries OSD name, vendor ID,
  power status, and CEC version for every responding remote device.
  """
  @spec scan_topology(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def scan_topology(%__MODULE__{} = adap, opts \\ []) do
    with {:ok, la_info} <- logical_addresses(adap) do
      own_addrs = la_info.log_addrs
      initiator = Keyword.get(opts, :initiator, List.first(own_addrs) || 15)
      timeout = Keyword.get(opts, :timeout, 600)

      devices =
        for addr <- 0..14,
            addr not in own_addrs,
            match?({:ok, :present}, poll(adap, initiator, addr)) do
          %{
            logical_address: addr,
            role: Address.logical_name(addr),
            osd_name: query_value(adap, initiator, addr, :give_osd_name, timeout),
            vendor_id: query_value(adap, initiator, addr, :give_device_vendor_id, timeout),
            power_status: query_value(adap, initiator, addr, :give_device_power_status, timeout),
            cec_version: query_value(adap, initiator, addr, :get_cec_version, timeout)
          }
        end

      {:ok, devices}
    end
  end

  @doc """
  Reads one pending incoming CEC frame (`CEC_RECEIVE`, non-blocking when `timeout_ms == 0`).
  """
  @spec receive_frame(t(), non_neg_integer()) ::
          {:ok, %{frame: Frame.t(), message: Message.t(), rx_ts_ns: non_neg_integer()}}
          | {:error, term()}
  def receive_frame(%__MODULE__{ref: ref}, timeout_ms \\ 0) do
    with {:ok, raw_msg} <- NIF.adapter_receive(ref, timeout_ms),
         {:ok, frame} <- Frame.decode(raw_msg.raw) do
      {:ok,
       %{
         frame: frame,
         message: Message.decode(frame),
         sequence: raw_msg.sequence,
         rx_ts_ns: raw_msg.rx_ts_ns,
         rx_status: decode_bits(raw_msg.rx_status, @rx_status_bits)
       }}
    end
  end

  @doc """
  Drains all currently queued kernel CEC events (`CEC_DQEVENT`).
  """
  @spec dequeue_events(t()) :: [map()]
  def dequeue_events(%__MODULE__{ref: ref}) do
    do_dequeue_events(ref, [])
  end

  @doc """
  Arms asynchronous read readiness notification via `enif_select`.

  The calling process receives `{:select, adap.ref, :cadence_cec_read, :ready_input}`
  when incoming CEC frames are ready to read.
  """
  @spec select_read(t()) :: :ok | {:error, term()}
  def select_read(%__MODULE__{ref: ref}), do: NIF.adapter_select_read(ref)

  defp do_dequeue_events(ref, acc) do
    case NIF.adapter_dequeue_event(ref) do
      {:ok, %{type: :state_change} = ev} ->
        ev = Map.put(ev, :physical_address, Address.decode_physical(ev.phys_addr))
        do_dequeue_events(ref, [ev | acc])

      {:ok, ev} ->
        do_dequeue_events(ref, [ev | acc])

      {:error, :eagain} ->
        Enum.reverse(acc)

      {:error, _} ->
        Enum.reverse(acc)
    end
  end

  defp query_value(adap, init, dest, query, timeout) do
    case send_message(adap, init, dest, query, expect_reply: true, timeout: timeout) do
      {:ok, %{rx_ok?: true, reply_message: {:set_osd_name, name}}} -> name
      {:ok, %{rx_ok?: true, reply_message: {:device_vendor_id, oui}}} -> oui
      {:ok, %{rx_ok?: true, reply_message: {:report_power_status, st}}} -> st
      {:ok, %{rx_ok?: true, reply_message: {:cec_version, ver}}} -> ver
      _ -> nil
    end
  end

  defp decode_caps(raw) do
    %{
      driver: raw.driver,
      name: raw.name,
      available_log_addrs: raw.available_log_addrs,
      version: raw.version,
      raw_capabilities: raw.capabilities,
      capabilities: decode_bits(raw.capabilities, @cap_bits)
    }
  end

  defp decode_bits(val, pairs) do
    for {bit, atom} <- pairs, (val &&& bit) != 0, do: atom
  end

  defp encode_mode(:none), do: 0
  defp encode_mode(:initiator), do: @mode_initiator
  defp encode_mode(:initiator_follower), do: @mode_initiator ||| @mode_follower
  defp encode_mode(:exclusive), do: @mode_excl_initiator ||| @mode_excl_follower
  defp encode_mode(:exclusive_passthru), do: @mode_excl_initiator ||| @mode_excl_follower_passthru
  defp encode_mode(:monitor), do: @mode_monitor
  defp encode_mode(:monitor_all), do: @mode_monitor_all
  defp encode_mode(raw) when is_integer(raw) and raw >= 0, do: raw

  defp maybe_bit(acc, true, bit), do: acc ||| bit
  defp maybe_bit(acc, false, _bit), do: acc
end

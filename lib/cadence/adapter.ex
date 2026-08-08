defmodule Cadence.Adapter do
  @moduledoc """
  Low-level handle to an open Linux HDMI CEC adapter (`/dev/cecN`).

  Wraps the underlying `<linux/cec.h>` NIF resource for capability inspection,
  physical/logical address configuration, frame transmission/reception, topology
  scanning, and asynchronous `POLLIN | POLLPRI` readiness notifications via
  `watch/1`, `arm_watch/1`, and `unwatch/1`.
  """

  import Bitwise

  alias Cadence.{Address, Frame, Message, NIF}

  @mode_initiator 0x01
  @mode_excl_initiator 0x02
  @mode_follower 0x10
  @mode_excl_follower 0x20
  @mode_excl_follower_passthru 0x30
  @mode_monitor_pin 0xD0
  @mode_monitor 0xE0
  @mode_monitor_all 0xF0

  @max_log_addrs 4
  @max_receive_timeout_ms 60_000
  @default_max_events 64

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
    processor: {7, 5, 0x04},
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

  @type decoded_mode :: %{
          raw: non_neg_integer(),
          mode: mode(),
          initiator: :none | :shared | :exclusive | {:unknown, non_neg_integer()},
          follower:
            :none
            | :shared
            | :exclusive
            | :exclusive_passthru
            | :monitor_pin
            | :monitor
            | :monitor_all
            | {:unknown, non_neg_integer()}
        }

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
  def open(path \\ "/dev/cec0", opts \\ [])

  def open(path, opts) when is_binary(path) and is_list(opts) do
    if NIF.loaded?() do
      with {:ok, mode_val} <- encode_mode(Keyword.get(opts, :mode, :initiator_follower)),
           {:ok, {ref, raw_caps}} <- NIF.adapter_open(path, mode_val) do
        {:ok, %__MODULE__{ref: ref, path: path, caps: decode_caps(raw_caps)}}
      end
    else
      {:error, :nif_not_loaded}
    end
  end

  def open(path, _opts) when not is_binary(path), do: {:error, {:invalid_path, path}}
  def open(_path, opts), do: {:error, {:invalid_options, opts}}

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
  Reads the current adapter mode (`CEC_G_MODE`) and decodes initiator/follower flags symmetrically.
  """
  @spec mode(t()) :: {:ok, decoded_mode()} | {:error, term()}
  def mode(%__MODULE__{ref: ref}) do
    case NIF.adapter_get_mode(ref) do
      {:ok, raw} -> {:ok, decode_mode(raw)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Updates the adapter mode via `CEC_S_MODE`.
  """
  @spec set_mode(t(), mode()) :: :ok | {:error, term()}
  def set_mode(%__MODULE__{ref: ref}, mode) do
    with {:ok, mode_val} <- encode_mode(mode) do
      NIF.adapter_set_mode(ref, mode_val)
    end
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
    with {:ok, u16} <- Address.encode_physical(pa) do
      NIF.adapter_set_phys_addr(ref, u16)
    end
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
      `:specific`, `:processor`, `:unregistered`, or a list of up to 4 device types
    * `:osd_name` - up to 14-byte printable ASCII OSD name (default: `"Cadence"`)
    * `:cec_version` - `:v2_0` (default), `:v1_4`, `:v1_3a`, or raw byte `0..255`
    * `:vendor_id` - 24-bit IEEE OUI (default: `0x000C03` HDMI)
    * `:allow_rc_passthru` - allow remote control passthrough (default: `true`)
    * `:allow_unreg_fallback` - fall back to unregistered LA 15 if bus full (default: `false`)
    * `:clear_existing` - clear previously claimed logical addresses automatically when
      `CEC_ADAP_S_LOG_ADDRS` returns `:ebusy` (default: `true`)
  """
  @spec configure(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def configure(adap, opts \\ [])

  def configure(%__MODULE__{ref: ref} = adap, opts) when is_list(opts) do
    with {:ok, cfg} <- validate_configure_opts(opts) do
      case NIF.adapter_set_log_addrs(
             ref,
             cfg.cec_ver,
             cfg.vendor_id,
             cfg.flags,
             cfg.osd_name,
             cfg.entries
           ) do
        {:error, :ebusy} when cfg.clear_existing ->
          with {:ok, _} <- clear_logical_addresses(adap) do
            NIF.adapter_set_log_addrs(
              ref,
              cfg.cec_ver,
              cfg.vendor_id,
              cfg.flags,
              cfg.osd_name,
              cfg.entries
            )
          end

        other ->
          other
      end
    end
  end

  def configure(%__MODULE__{}, opts), do: {:error, {:invalid_options, opts}}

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
    * `:reply` - expected reply opcode byte `0..255` (default: `0` = no wait for reply)
    * `:timeout` - reply wait timeout in milliseconds (default: `1000` when `:reply > 0`, else `0`)
    * `:flags` - raw `CEC_MSG_FL_*` flags (default: `0`)
  """
  @spec transmit(t(), Frame.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def transmit(adap, frame, opts \\ [])

  def transmit(%__MODULE__{ref: ref}, %Frame{} = frame, opts) when is_list(opts) do
    with {:ok, %{reply: reply_op, timeout: timeout_ms, flags: flags}} <-
           validate_transmit_opts(opts),
         {:ok, raw} <- Frame.encode(frame),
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
         tx_ok: (res.tx_status &&& 0x01) != 0,
         tx_nacked: (res.tx_status &&& 0x04) != 0,
         tx_status: decode_bits(res.tx_status, @tx_status_bits),
         rx_ok: (res.rx_status &&& 0x01) != 0,
         rx_status: decode_bits(res.rx_status, @rx_status_bits),
         tx_ts_ns: res.tx_ts_ns,
         rx_ts_ns: res.rx_ts_ns,
         tx_nack_cnt: res.tx_nack_cnt,
         reply_frame: reply_frame,
         reply_message: if(reply_frame, do: Message.decode(reply_frame), else: nil)
       }}
    end
  end

  def transmit(%__MODULE__{}, %Frame{}, opts), do: {:error, {:invalid_options, opts}}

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
  def send_message(adap, initiator, destination, msg, opts \\ [])

  def send_message(%__MODULE__{} = adap, initiator, destination, msg, opts) when is_list(opts) do
    with {:ok, reply_op} <- resolve_reply_opcode(msg, opts),
         {:ok, frame} <- Message.encode(initiator, destination, msg) do
      transmit(adap, frame, Keyword.put(opts, :reply, reply_op))
    end
  end

  def send_message(%__MODULE__{}, _init, _dest, _msg, opts),
    do: {:error, {:invalid_options, opts}}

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
    with {:ok, frame} <- Frame.poll(initiator, destination) do
      case transmit(adap, frame) do
        {:ok, %{tx_ok: true}} -> {:ok, :present}
        {:ok, %{tx_nacked: true}} -> {:ok, :absent}
        {:ok, other} -> {:error, {:poll_failed, other.tx_status}}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Scans logical addresses `0..14` on the CEC bus and queries OSD name, vendor ID,
  power status, and CEC version for every responding remote device.
  """
  @spec scan_topology(t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def scan_topology(adap, opts \\ [])

  def scan_topology(%__MODULE__{} = adap, opts) when is_list(opts) do
    timeout = Keyword.get(opts, :timeout, 600)

    with :ok <- validate_non_neg_int(timeout, :invalid_timeout),
         {:ok, la_info} <- logical_addresses(adap),
         {:ok, initiator} <- resolve_scan_initiator(opts, la_info.log_addrs) do
      own_addrs = la_info.log_addrs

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

  def scan_topology(%__MODULE__{}, opts), do: {:error, {:invalid_options, opts}}

  @doc """
  Reads one pending incoming CEC frame (`CEC_RECEIVE`, non-blocking when `timeout_ms == 0`).

  `timeout_ms` must be in `0..60_000`.
  """
  @spec receive_frame(t(), non_neg_integer()) ::
          {:ok, %{frame: Frame.t(), message: Message.t(), rx_ts_ns: non_neg_integer()}}
          | {:error, term()}
  def receive_frame(%__MODULE__{ref: ref}, timeout_ms \\ 0) do
    if is_integer(timeout_ms) and timeout_ms >= 0 and timeout_ms <= @max_receive_timeout_ms do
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
    else
      {:error, {:invalid_timeout, timeout_ms}}
    end
  end

  @doc """
  Drains up to `:max_events` (default `64`) currently queued kernel CEC events (`CEC_DQEVENT`).
  """
  @spec dequeue_events(t(), keyword()) :: [map()]
  def dequeue_events(%__MODULE__{ref: ref}, opts \\ []) when is_list(opts) do
    max_events =
      case Keyword.get(opts, :max_events, @default_max_events) do
        n when is_integer(n) and n >= 0 -> n
        _ -> @default_max_events
      end

    do_dequeue_events(ref, max_events, [])
  end

  @doc """
  Starts asynchronous `POLLIN | POLLPRI` readiness notifications for the calling process.

  The calling process receives `{:cadence_ready, adap.ref, flags}` where `flags` is
  a non-empty list containing `:rx` (incoming frames), `:event` (kernel CEC events
  such as `STATE_CHANGE` or `LOST_MSGS`), and/or `:hup` (device hangup or error).

  Notifications are one-shot (edge-armed): after draining pending events and frames,
  call `arm_watch/1` to re-arm polling. If the watching process terminates, the NIF
  monitor automatically stops the watcher and releases the underlying device descriptor.
  """
  @spec watch(t()) :: :ok | {:error, term()}
  def watch(%__MODULE__{ref: ref}), do: NIF.adapter_watch_start(ref)

  @doc """
  Re-arms the watcher thread after draining frames and events from a `{:cadence_ready, ref, flags}` notification.
  """
  @spec arm_watch(t()) :: :ok | {:error, term()}
  def arm_watch(%__MODULE__{ref: ref}), do: NIF.adapter_watch_arm(ref)

  @doc """
  Stops the watcher thread cleanly and removes the NIF process monitor.
  """
  @spec unwatch(t()) :: :ok | {:error, term()}
  def unwatch(%__MODULE__{ref: ref}), do: NIF.adapter_watch_stop(ref)

  @doc false
  @spec encode_mode(term()) :: {:ok, non_neg_integer()} | {:error, {:invalid_mode, term()}}
  def encode_mode(:none), do: {:ok, 0}
  def encode_mode(:initiator), do: {:ok, @mode_initiator}
  def encode_mode(:initiator_follower), do: {:ok, @mode_initiator ||| @mode_follower}
  def encode_mode(:exclusive), do: {:ok, @mode_excl_initiator ||| @mode_excl_follower}

  def encode_mode(:exclusive_passthru),
    do: {:ok, @mode_excl_initiator ||| @mode_excl_follower_passthru}

  def encode_mode(:monitor), do: {:ok, @mode_monitor}
  def encode_mode(:monitor_all), do: {:ok, @mode_monitor_all}

  def encode_mode(raw) when is_integer(raw) and raw >= 0 and raw <= 0xFFFFFFFF, do: {:ok, raw}
  def encode_mode(other), do: {:error, {:invalid_mode, other}}

  @doc false
  @spec decode_mode(non_neg_integer()) :: decoded_mode()
  def decode_mode(raw) when is_integer(raw) and raw >= 0 do
    init_bits = raw &&& 0x0F
    follow_bits = raw &&& 0xF0

    initiator =
      case init_bits do
        0x00 -> :none
        @mode_initiator -> :shared
        @mode_excl_initiator -> :exclusive
        other -> {:unknown, other}
      end

    follower =
      case follow_bits do
        0x00 -> :none
        @mode_follower -> :shared
        @mode_excl_follower -> :exclusive
        @mode_excl_follower_passthru -> :exclusive_passthru
        @mode_monitor_pin -> :monitor_pin
        @mode_monitor -> :monitor
        @mode_monitor_all -> :monitor_all
        other -> {:unknown, other}
      end

    mode_atom =
      case raw do
        0 -> :none
        @mode_initiator -> :initiator
        0x11 -> :initiator_follower
        0x22 -> :exclusive
        0x32 -> :exclusive_passthru
        @mode_monitor -> :monitor
        @mode_monitor_all -> :monitor_all
        other -> other
      end

    %{
      raw: raw,
      mode: mode_atom,
      initiator: initiator,
      follower: follower
    }
  end

  @doc false
  @spec validate_configure_opts(keyword()) :: {:ok, map()} | {:error, term()}
  def validate_configure_opts(opts) when is_list(opts) do
    types =
      case Keyword.get(opts, :device_type, :playback) do
        list when is_list(list) -> list
        single -> [single]
      end

    osd_raw = Keyword.get(opts, :osd_name, "Cadence")
    cec_ver_raw = Keyword.get(opts, :cec_version, :v2_0)
    vendor_id = Keyword.get(opts, :vendor_id, @default_vendor_id)
    allow_unreg = Keyword.get(opts, :allow_unreg_fallback, false)
    allow_rc = Keyword.get(opts, :allow_rc_passthru, true)
    clear_existing = Keyword.get(opts, :clear_existing, true)

    with {:ok, entries} <- validate_device_types(types),
         {:ok, osd_name} <- validate_osd_name(osd_raw),
         {:ok, cec_ver} <- validate_cec_version(cec_ver_raw),
         :ok <- validate_vendor_id(vendor_id),
         :ok <- validate_bool(allow_unreg, :allow_unreg_fallback),
         :ok <- validate_bool(allow_rc, :allow_rc_passthru),
         :ok <- validate_bool(clear_existing, :clear_existing) do
      flags =
        0
        |> maybe_bit(allow_unreg, @flag_allow_unreg_fallback)
        |> maybe_bit(allow_rc, @flag_allow_rc_passthru)

      {:ok,
       %{
         entries: entries,
         osd_name: osd_name,
         cec_ver: cec_ver,
         vendor_id: vendor_id,
         flags: flags,
         clear_existing: clear_existing
       }}
    end
  end

  @doc false
  @spec validate_transmit_opts(keyword()) ::
          {:ok, %{reply: byte(), timeout: non_neg_integer(), flags: non_neg_integer()}}
          | {:error, term()}
  def validate_transmit_opts(opts) when is_list(opts) do
    reply_op = Keyword.get(opts, :reply, 0)

    with :ok <- validate_reply_opcode(reply_op) do
      default_timeout = if reply_op > 0, do: 1_000, else: 0
      timeout_ms = Keyword.get(opts, :timeout, default_timeout)
      flags = Keyword.get(opts, :flags, 0)

      with :ok <- validate_non_neg_int(timeout_ms, :invalid_timeout),
           :ok <- validate_non_neg_int(flags, :invalid_flags) do
        {:ok, %{reply: reply_op, timeout: timeout_ms, flags: flags}}
      end
    end
  end

  defp resolve_reply_opcode(msg, opts) do
    cond do
      Keyword.has_key?(opts, :reply) ->
        reply_op = Keyword.get(opts, :reply)
        with :ok <- validate_reply_opcode(reply_op), do: {:ok, reply_op}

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

  defp resolve_scan_initiator(opts, own_addrs) do
    case Keyword.fetch(opts, :initiator) do
      {:ok, init} -> Address.logical(init)
      :error -> {:ok, List.first(own_addrs) || 15}
    end
  end

  defp validate_device_types(types) when length(types) > @max_log_addrs do
    {:error, :too_many_logical_addresses}
  end

  defp validate_device_types(types) do
    Enum.reduce_while(types, {:ok, []}, fn dt, {:ok, acc} ->
      case Map.fetch(@device_profiles, dt) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        :error -> {:halt, {:error, {:invalid_device_type, dt}}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp validate_osd_name(name) when is_binary(name), do: {:ok, Message.sanitize_osd_name(name)}
  defp validate_osd_name(other), do: {:error, {:invalid_osd_name, other}}

  defp validate_cec_version(ver) when is_integer(ver) and ver in 0..255, do: {:ok, ver}

  defp validate_cec_version(ver) when is_atom(ver) do
    case Map.fetch(@cec_version_codes, ver) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:invalid_cec_version, ver}}
    end
  end

  defp validate_cec_version(other), do: {:error, {:invalid_cec_version, other}}

  defp validate_vendor_id(id) when is_integer(id) and id >= 0 and id <= 0xFFFFFF, do: :ok
  defp validate_vendor_id(other), do: {:error, {:invalid_vendor_id, other}}

  defp validate_bool(val, _key) when is_boolean(val), do: :ok
  defp validate_bool(val, key), do: {:error, {:invalid_option, key, val}}

  defp validate_reply_opcode(op) when is_integer(op) and op in 0..255, do: :ok
  defp validate_reply_opcode(other), do: {:error, {:invalid_reply_opcode, other}}

  defp validate_non_neg_int(val, _tag) when is_integer(val) and val >= 0 and val <= 0xFFFFFFFF,
    do: :ok

  defp validate_non_neg_int(val, tag), do: {:error, {tag, val}}

  defp do_dequeue_events(_ref, 0, acc), do: Enum.reverse(acc)

  defp do_dequeue_events(ref, remaining, acc) do
    case NIF.adapter_dequeue_event(ref) do
      {:ok, %{type: :state_change} = ev} ->
        ev = Map.put(ev, :physical_address, Address.decode_physical(ev.phys_addr))
        do_dequeue_events(ref, remaining - 1, [ev | acc])

      {:ok, ev} ->
        do_dequeue_events(ref, remaining - 1, [ev | acc])

      {:error, :eagain} ->
        Enum.reverse(acc)

      {:error, _} ->
        Enum.reverse(acc)
    end
  end

  defp query_value(adap, init, dest, query, timeout) do
    case send_message(adap, init, dest, query, expect_reply: true, timeout: timeout) do
      {:ok, %{rx_ok: true, reply_message: {:set_osd_name, name}}} -> name
      {:ok, %{rx_ok: true, reply_message: {:device_vendor_id, oui}}} -> oui
      {:ok, %{rx_ok: true, reply_message: {:report_power_status, st}}} -> st
      {:ok, %{rx_ok: true, reply_message: {:cec_version, ver}}} -> ver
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

  defp maybe_bit(acc, true, bit), do: acc ||| bit
  defp maybe_bit(acc, false, _bit), do: acc
end

defimpl Inspect, for: Cadence.Adapter do
  def inspect(%Cadence.Adapter{path: path, caps: caps}, _opts) do
    driver = if is_map(caps), do: Map.get(caps, :driver, "unknown"), else: "unknown"
    name = if is_map(caps), do: Map.get(caps, :name, "unknown"), else: "unknown"
    "#Cadence.Adapter<#{path} driver=#{Kernel.inspect(driver)} name=#{Kernel.inspect(name)}>"
  end
end

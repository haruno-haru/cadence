defmodule Cadence.Message do
  @moduledoc """
  Pure-Elixir HDMI CEC 1.4 / 2.0 command encoder and decoder.

  Translates between symbolic Elixir terms (such as `:image_view_on`,
  `:standby`, `{:active_source, {1, 0, 0, 0}}`, `{:user_control_pressed, :volume_up}`,
  `{:report_audio_status, 42, false}`) and `%Cadence.Frame{}` wire packets.
  """

  import Bitwise

  alias Cadence.{Address, Frame, UIKey}

  @op_feature_abort 0x00
  @op_image_view_on 0x04
  @op_text_view_on 0x0D
  @op_set_menu_language 0x32
  @op_standby 0x36
  @op_user_control_pressed 0x44
  @op_user_control_released 0x45
  @op_give_osd_name 0x46
  @op_set_osd_name 0x47
  @op_system_audio_mode_request 0x70
  @op_give_audio_status 0x71
  @op_set_system_audio_mode 0x72
  @op_report_audio_status 0x7A
  @op_give_system_audio_mode_status 0x7D
  @op_system_audio_mode_status 0x7E
  @op_routing_change 0x80
  @op_routing_information 0x81
  @op_active_source 0x82
  @op_give_physical_address 0x83
  @op_report_physical_address 0x84
  @op_request_active_source 0x85
  @op_set_stream_path 0x86
  @op_device_vendor_id 0x87
  @op_give_device_vendor_id 0x8C
  @op_give_device_power_status 0x8F
  @op_report_power_status 0x90
  @op_get_menu_language 0x91
  @op_inactive_source 0x9D
  @op_cec_version 0x9E
  @op_get_cec_version 0x9F
  @op_initiate_arc 0xC0
  @op_report_arc_initiated 0xC1
  @op_report_arc_terminated 0xC2
  @op_request_arc_initiation 0xC3
  @op_request_arc_termination 0xC4
  @op_terminate_arc 0xC5

  @power_states %{
    0x00 => :on,
    0x01 => :standby,
    0x02 => :in_transition_standby_to_on,
    0x03 => :in_transition_on_to_standby
  }
  @power_to_byte Map.new(@power_states, fn {k, v} -> {v, k} end)

  @cec_versions %{
    0x04 => :v1_3a,
    0x05 => :v1_4,
    0x06 => :v2_0
  }
  @version_to_byte Map.new(@cec_versions, fn {k, v} -> {v, k} end)

  @device_types %{
    0 => :tv,
    1 => :recording,
    2 => :reserved,
    3 => :tuner,
    4 => :playback,
    5 => :audio_system,
    6 => :switch,
    7 => :processor
  }
  @device_type_to_byte @device_types
                       |> Map.new(fn {k, v} -> {v, k} end)
                       |> Map.put(:specific, 7)

  @abort_reasons %{
    0 => :unrecognized_opcode,
    1 => :not_in_correct_mode,
    2 => :cannot_provide_source,
    3 => :invalid_operand,
    4 => :refused,
    5 => :unable_to_determine
  }
  @abort_to_byte Map.new(@abort_reasons, fn {k, v} -> {v, k} end)

  @expected_replies %{
    :give_osd_name => @op_set_osd_name,
    :give_device_vendor_id => @op_device_vendor_id,
    :give_device_power_status => @op_report_power_status,
    :give_physical_address => @op_report_physical_address,
    :get_cec_version => @op_cec_version,
    :give_audio_status => @op_report_audio_status,
    :give_system_audio_mode_status => @op_system_audio_mode_status,
    :get_menu_language => @op_set_menu_language,
    :initiate_arc => @op_report_arc_initiated,
    :terminate_arc => @op_report_arc_terminated,
    :request_arc_initiation => @op_initiate_arc,
    :request_arc_termination => @op_terminate_arc
  }

  @type power_status ::
          :on
          | :standby
          | :in_transition_standby_to_on
          | :in_transition_on_to_standby
          | byte()

  @type cec_version :: :v1_3a | :v1_4 | :v2_0 | byte()

  @type device_type ::
          :tv
          | :recording
          | :reserved
          | :tuner
          | :playback
          | :audio_system
          | :switch
          | :processor
          | :specific
          | byte()

  @type abort_reason ::
          :unrecognized_opcode
          | :not_in_correct_mode
          | :cannot_provide_source
          | :invalid_operand
          | :refused
          | :unable_to_determine
          | byte()

  @type audio_volume :: 0..100 | {:unknown, 101..127}

  @type t ::
          :poll
          | :image_view_on
          | :text_view_on
          | :standby
          | :user_control_released
          | :give_osd_name
          | :give_audio_status
          | :give_system_audio_mode_status
          | :give_physical_address
          | :request_active_source
          | :give_device_vendor_id
          | :give_device_power_status
          | :get_menu_language
          | :get_cec_version
          | :initiate_arc
          | :report_arc_initiated
          | :report_arc_terminated
          | :request_arc_initiation
          | :request_arc_termination
          | :terminate_arc
          | {:feature_abort, byte(), abort_reason()}
          | {:set_osd_name, String.t()}
          | {:set_menu_language, String.t()}
          | {:user_control_pressed, UIKey.key()}
          | {:system_audio_mode_request,
             Address.physical() | String.t() | non_neg_integer() | nil}
          | {:set_system_audio_mode, boolean()}
          | {:system_audio_mode_status, boolean()}
          | {:report_audio_status, audio_volume(), boolean()}
          | {:routing_change, Address.physical() | String.t() | non_neg_integer(),
             Address.physical() | String.t() | non_neg_integer()}
          | {:routing_information, Address.physical() | String.t() | non_neg_integer()}
          | {:active_source, Address.physical() | String.t() | non_neg_integer()}
          | {:inactive_source, Address.physical() | String.t() | non_neg_integer()}
          | {:set_stream_path, Address.physical() | String.t() | non_neg_integer()}
          | {:report_physical_address, Address.physical() | String.t() | non_neg_integer(),
             device_type()}
          | {:device_vendor_id, non_neg_integer()}
          | {:report_power_status, power_status()}
          | {:cec_version, cec_version()}
          | {:raw, byte(), binary()}

  @doc """
  Returns the standard CEC reply opcode for query commands (or `0` if none).
  """
  @spec expected_reply_opcode(t()) :: byte()
  def expected_reply_opcode(msg) when is_atom(msg), do: Map.get(@expected_replies, msg, 0)
  def expected_reply_opcode(_), do: 0

  @doc """
  Sanitizes an OSD name to at most 14 printable ASCII bytes (`0x20..0x7E`).

  Non-ASCII bytes and control characters are removed without splitting UTF-8 sequences.
  """
  @spec sanitize_osd_name(binary()) :: binary()
  def sanitize_osd_name(name) when is_binary(name) do
    sanitized = for <<b <- name>>, b in 0x20..0x7E, into: <<>>, do: <<b>>
    binary_part(sanitized, 0, min(byte_size(sanitized), 14))
  end

  @doc false
  @spec encode_power_status(term()) :: {:ok, byte()} | {:error, {:invalid_power_status, term()}}
  def encode_power_status(status) when is_integer(status) and status in 0..255, do: {:ok, status}

  def encode_power_status(status) when is_atom(status) do
    case Map.fetch(@power_to_byte, status) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, {:invalid_power_status, status}}
    end
  end

  def encode_power_status(other), do: {:error, {:invalid_power_status, other}}

  @doc """
  Encodes a high-level command into a `%Cadence.Frame{}`.
  """
  @spec encode(
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name(),
          t()
        ) ::
          {:ok, Frame.t()} | {:error, term()}
  def encode(initiator, destination, :poll), do: Frame.poll(initiator, destination)

  def encode(init, dest, :image_view_on), do: Frame.new(init, dest, @op_image_view_on)
  def encode(init, dest, :text_view_on), do: Frame.new(init, dest, @op_text_view_on)
  def encode(init, dest, :standby), do: Frame.new(init, dest, @op_standby)

  def encode(init, dest, :user_control_released),
    do: Frame.new(init, dest, @op_user_control_released)

  def encode(init, dest, :give_osd_name), do: Frame.new(init, dest, @op_give_osd_name)
  def encode(init, dest, :give_audio_status), do: Frame.new(init, dest, @op_give_audio_status)

  def encode(init, dest, :give_system_audio_mode_status),
    do: Frame.new(init, dest, @op_give_system_audio_mode_status)

  def encode(init, dest, :give_physical_address),
    do: Frame.new(init, dest, @op_give_physical_address)

  def encode(init, dest, :request_active_source),
    do: Frame.new(init, dest, @op_request_active_source)

  def encode(init, dest, :give_device_vendor_id),
    do: Frame.new(init, dest, @op_give_device_vendor_id)

  def encode(init, dest, :give_device_power_status),
    do: Frame.new(init, dest, @op_give_device_power_status)

  def encode(init, dest, :get_menu_language), do: Frame.new(init, dest, @op_get_menu_language)
  def encode(init, dest, :get_cec_version), do: Frame.new(init, dest, @op_get_cec_version)
  def encode(init, dest, :initiate_arc), do: Frame.new(init, dest, @op_initiate_arc)

  def encode(init, dest, :report_arc_initiated),
    do: Frame.new(init, dest, @op_report_arc_initiated)

  def encode(init, dest, :report_arc_terminated),
    do: Frame.new(init, dest, @op_report_arc_terminated)

  def encode(init, dest, :request_arc_initiation),
    do: Frame.new(init, dest, @op_request_arc_initiation)

  def encode(init, dest, :request_arc_termination),
    do: Frame.new(init, dest, @op_request_arc_termination)

  def encode(init, dest, :terminate_arc), do: Frame.new(init, dest, @op_terminate_arc)

  def encode(init, dest, {:feature_abort, orig_op, reason}) do
    with :ok <- validate_byte(orig_op, :invalid_opcode),
         {:ok, r} <- encode_abort_reason(reason) do
      Frame.new(init, dest, @op_feature_abort, <<orig_op, r>>)
    end
  end

  def encode(init, dest, {:set_osd_name, name}) when is_binary(name) do
    Frame.new(init, dest, @op_set_osd_name, sanitize_osd_name(name))
  end

  def encode(_init, _dest, {:set_osd_name, other}), do: {:error, {:invalid_osd_name, other}}

  def encode(init, dest, {:set_menu_language, <<_, _, _>> = lang}) do
    Frame.new(init, dest, @op_set_menu_language, lang)
  end

  def encode(_init, _dest, {:set_menu_language, other}),
    do: {:error, {:invalid_menu_language, other}}

  def encode(init, dest, {:user_control_pressed, key}) do
    with {:ok, code} <- UIKey.encode(key) do
      Frame.new(init, dest, @op_user_control_pressed, <<code>>)
    end
  end

  def encode(init, dest, {:system_audio_mode_request, nil}) do
    Frame.new(init, dest, @op_system_audio_mode_request)
  end

  def encode(init, dest, {:system_audio_mode_request, phys}) do
    with {:ok, pa} <- Address.encode_physical(phys) do
      Frame.new(init, dest, @op_system_audio_mode_request, <<pa::big-unsigned-16>>)
    end
  end

  def encode(init, dest, {:set_system_audio_mode, on?}) when is_boolean(on?) do
    Frame.new(init, dest, @op_set_system_audio_mode, <<if(on?, do: 1, else: 0)>>)
  end

  def encode(init, dest, {:system_audio_mode_status, on?}) when is_boolean(on?) do
    Frame.new(init, dest, @op_system_audio_mode_status, <<if(on?, do: 1, else: 0)>>)
  end

  def encode(init, dest, {:report_audio_status, vol, muted?})
      when is_integer(vol) and vol in 0..100 and is_boolean(muted?) do
    b = (if(muted?, do: 0x80, else: 0x00) ||| vol) &&& 0xFF
    Frame.new(init, dest, @op_report_audio_status, <<b>>)
  end

  def encode(init, dest, {:report_audio_status, {:unknown, vol}, muted?})
      when is_integer(vol) and vol in 101..127 and is_boolean(muted?) do
    b = (if(muted?, do: 0x80, else: 0x00) ||| vol) &&& 0xFF
    Frame.new(init, dest, @op_report_audio_status, <<b>>)
  end

  def encode(_init, _dest, {:report_audio_status, vol, muted?}) do
    {:error, {:invalid_audio_status, {vol, muted?}}}
  end

  def encode(init, dest, {:routing_change, old_phys, new_phys}) do
    with {:ok, old_pa} <- Address.encode_physical(old_phys),
         {:ok, new_pa} <- Address.encode_physical(new_phys) do
      Frame.new(
        init,
        dest,
        @op_routing_change,
        <<old_pa::big-unsigned-16, new_pa::big-unsigned-16>>
      )
    end
  end

  def encode(init, dest, {:routing_information, phys}) do
    with {:ok, pa} <- Address.encode_physical(phys) do
      Frame.new(init, dest, @op_routing_information, <<pa::big-unsigned-16>>)
    end
  end

  def encode(init, dest, {:active_source, phys}) do
    with {:ok, pa} <- Address.encode_physical(phys) do
      Frame.new(init, dest, @op_active_source, <<pa::big-unsigned-16>>)
    end
  end

  def encode(init, dest, {:inactive_source, phys}) do
    with {:ok, pa} <- Address.encode_physical(phys) do
      Frame.new(init, dest, @op_inactive_source, <<pa::big-unsigned-16>>)
    end
  end

  def encode(init, dest, {:set_stream_path, phys}) do
    with {:ok, pa} <- Address.encode_physical(phys) do
      Frame.new(init, dest, @op_set_stream_path, <<pa::big-unsigned-16>>)
    end
  end

  def encode(init, dest, {:report_physical_address, phys, dev_type}) do
    with {:ok, pa} <- Address.encode_physical(phys),
         {:ok, dt} <- encode_device_type(dev_type) do
      Frame.new(init, dest, @op_report_physical_address, <<pa::big-unsigned-16, dt::unsigned-8>>)
    end
  end

  def encode(init, dest, {:device_vendor_id, oui})
      when is_integer(oui) and oui >= 0 and oui <= 0xFFFFFF do
    Frame.new(init, dest, @op_device_vendor_id, <<oui::big-unsigned-24>>)
  end

  def encode(_init, _dest, {:device_vendor_id, other}), do: {:error, {:invalid_vendor_id, other}}

  def encode(init, dest, {:report_power_status, status}) do
    with {:ok, b} <- encode_power_status(status) do
      Frame.new(init, dest, @op_report_power_status, <<b>>)
    end
  end

  def encode(init, dest, {:cec_version, ver}) do
    with {:ok, b} <- encode_cec_version(ver) do
      Frame.new(init, dest, @op_cec_version, <<b>>)
    end
  end

  def encode(init, dest, {:raw, opcode, operands}) do
    Frame.new(init, dest, opcode, operands)
  end

  def encode(_init, _dest, other), do: {:error, {:unsupported_message, other}}

  @doc """
  Decodes a `%Cadence.Frame{}` into a high-level symbolic CEC message term.
  """
  @spec decode(Frame.t()) :: t()
  def decode(%Frame{opcode: nil, operands: <<>>}), do: :poll
  def decode(%Frame{opcode: @op_image_view_on, operands: <<>>}), do: :image_view_on
  def decode(%Frame{opcode: @op_text_view_on, operands: <<>>}), do: :text_view_on
  def decode(%Frame{opcode: @op_standby, operands: <<>>}), do: :standby

  def decode(%Frame{opcode: @op_user_control_released, operands: <<>>}),
    do: :user_control_released

  def decode(%Frame{opcode: @op_give_osd_name, operands: <<>>}), do: :give_osd_name
  def decode(%Frame{opcode: @op_give_audio_status, operands: <<>>}), do: :give_audio_status

  def decode(%Frame{opcode: @op_give_system_audio_mode_status, operands: <<>>}),
    do: :give_system_audio_mode_status

  def decode(%Frame{opcode: @op_give_physical_address, operands: <<>>}),
    do: :give_physical_address

  def decode(%Frame{opcode: @op_request_active_source, operands: <<>>}),
    do: :request_active_source

  def decode(%Frame{opcode: @op_give_device_vendor_id, operands: <<>>}),
    do: :give_device_vendor_id

  def decode(%Frame{opcode: @op_give_device_power_status, operands: <<>>}),
    do: :give_device_power_status

  def decode(%Frame{opcode: @op_get_menu_language, operands: <<>>}), do: :get_menu_language
  def decode(%Frame{opcode: @op_get_cec_version, operands: <<>>}), do: :get_cec_version
  def decode(%Frame{opcode: @op_initiate_arc, operands: <<>>}), do: :initiate_arc
  def decode(%Frame{opcode: @op_report_arc_initiated, operands: <<>>}), do: :report_arc_initiated

  def decode(%Frame{opcode: @op_report_arc_terminated, operands: <<>>}),
    do: :report_arc_terminated

  def decode(%Frame{opcode: @op_request_arc_initiation, operands: <<>>}),
    do: :request_arc_initiation

  def decode(%Frame{opcode: @op_request_arc_termination, operands: <<>>}),
    do: :request_arc_termination

  def decode(%Frame{opcode: @op_terminate_arc, operands: <<>>}), do: :terminate_arc

  def decode(%Frame{
        opcode: @op_feature_abort,
        operands: <<orig_op::unsigned-8, reason::unsigned-8, _::binary>>
      }) do
    {:feature_abort, orig_op, Map.get(@abort_reasons, reason, reason)}
  end

  def decode(%Frame{opcode: @op_set_osd_name, operands: name}) do
    {:set_osd_name, name}
  end

  def decode(%Frame{opcode: @op_set_menu_language, operands: <<lang::binary-size(3), _::binary>>}) do
    {:set_menu_language, lang}
  end

  def decode(%Frame{opcode: @op_user_control_pressed, operands: <<code::unsigned-8, _::binary>>}) do
    {:user_control_pressed, UIKey.decode(code)}
  end

  def decode(%Frame{opcode: @op_system_audio_mode_request, operands: <<>>}) do
    {:system_audio_mode_request, nil}
  end

  def decode(%Frame{
        opcode: @op_system_audio_mode_request,
        operands: <<pa::big-unsigned-16, _::binary>>
      }) do
    {:system_audio_mode_request, Address.decode_physical(pa)}
  end

  def decode(%Frame{opcode: @op_set_system_audio_mode, operands: <<b::unsigned-8, _::binary>>}) do
    {:set_system_audio_mode, b != 0}
  end

  def decode(%Frame{opcode: @op_system_audio_mode_status, operands: <<b::unsigned-8, _::binary>>}) do
    {:system_audio_mode_status, b != 0}
  end

  def decode(%Frame{opcode: @op_report_audio_status, operands: <<b::unsigned-8, _::binary>>}) do
    muted? = (b &&& 0x80) != 0
    raw_vol = b &&& 0x7F
    vol = if raw_vol <= 100, do: raw_vol, else: {:unknown, raw_vol}
    {:report_audio_status, vol, muted?}
  end

  def decode(%Frame{
        opcode: @op_routing_change,
        operands: <<old_pa::big-unsigned-16, new_pa::big-unsigned-16, _::binary>>
      }) do
    {:routing_change, Address.decode_physical(old_pa), Address.decode_physical(new_pa)}
  end

  def decode(%Frame{
        opcode: @op_routing_information,
        operands: <<pa::big-unsigned-16, _::binary>>
      }) do
    {:routing_information, Address.decode_physical(pa)}
  end

  def decode(%Frame{opcode: @op_active_source, operands: <<pa::big-unsigned-16, _::binary>>}) do
    {:active_source, Address.decode_physical(pa)}
  end

  def decode(%Frame{opcode: @op_inactive_source, operands: <<pa::big-unsigned-16, _::binary>>}) do
    {:inactive_source, Address.decode_physical(pa)}
  end

  def decode(%Frame{opcode: @op_set_stream_path, operands: <<pa::big-unsigned-16, _::binary>>}) do
    {:set_stream_path, Address.decode_physical(pa)}
  end

  def decode(%Frame{
        opcode: @op_report_physical_address,
        operands: <<pa::big-unsigned-16, dt::unsigned-8, _::binary>>
      }) do
    {:report_physical_address, Address.decode_physical(pa), Map.get(@device_types, dt, dt)}
  end

  def decode(%Frame{opcode: @op_device_vendor_id, operands: <<oui::big-unsigned-24, _::binary>>}) do
    {:device_vendor_id, oui}
  end

  def decode(%Frame{opcode: @op_report_power_status, operands: <<st::unsigned-8, _::binary>>}) do
    {:report_power_status, Map.get(@power_states, st, st)}
  end

  def decode(%Frame{opcode: @op_cec_version, operands: <<ver::unsigned-8, _::binary>>}) do
    {:cec_version, Map.get(@cec_versions, ver, ver)}
  end

  def decode(%Frame{opcode: opcode, operands: operands}) do
    {:raw, opcode, operands}
  end

  defp validate_byte(val, _tag) when is_integer(val) and val in 0..255, do: :ok
  defp validate_byte(val, tag), do: {:error, {tag, val}}

  defp encode_cec_version(ver) when is_integer(ver) and ver in 0..255, do: {:ok, ver}

  defp encode_cec_version(ver) when is_atom(ver) do
    case Map.fetch(@version_to_byte, ver) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, {:invalid_cec_version, ver}}
    end
  end

  defp encode_cec_version(other), do: {:error, {:invalid_cec_version, other}}

  defp encode_device_type(dt) when is_integer(dt) and dt in 0..255, do: {:ok, dt}

  defp encode_device_type(dt) when is_atom(dt) do
    case Map.fetch(@device_type_to_byte, dt) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, {:invalid_device_type, dt}}
    end
  end

  defp encode_device_type(other), do: {:error, {:invalid_device_type, other}}

  defp encode_abort_reason(r) when is_integer(r) and r in 0..255, do: {:ok, r}

  defp encode_abort_reason(r) when is_atom(r) do
    case Map.fetch(@abort_to_byte, r) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, {:invalid_abort_reason, r}}
    end
  end

  defp encode_abort_reason(other), do: {:error, {:invalid_abort_reason, other}}
end

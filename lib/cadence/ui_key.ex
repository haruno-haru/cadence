defmodule Cadence.UIKey do
  @moduledoc """
  HDMI CEC User Control Pressed (`0x44`) remote control key code table.
  """

  @code_to_key %{
    0x00 => :select,
    0x01 => :up,
    0x02 => :down,
    0x03 => :left,
    0x04 => :right,
    0x05 => :right_up,
    0x06 => :right_down,
    0x07 => :left_up,
    0x08 => :left_down,
    0x09 => :root_menu,
    0x0A => :setup_menu,
    0x0B => :contents_menu,
    0x0C => :favorite_menu,
    0x0D => :back,
    0x10 => :media_top_menu,
    0x11 => :media_context_menu,
    0x20 => :digit_0,
    0x21 => :digit_1,
    0x22 => :digit_2,
    0x23 => :digit_3,
    0x24 => :digit_4,
    0x25 => :digit_5,
    0x26 => :digit_6,
    0x27 => :digit_7,
    0x28 => :digit_8,
    0x29 => :digit_9,
    0x2A => :dot,
    0x2B => :enter,
    0x2C => :clear,
    0x30 => :channel_up,
    0x31 => :channel_down,
    0x32 => :previous_channel,
    0x33 => :sound_select,
    0x34 => :input_select,
    0x35 => :display_info,
    0x36 => :help,
    0x37 => :page_up,
    0x38 => :page_down,
    0x40 => :power,
    0x41 => :volume_up,
    0x42 => :volume_down,
    0x43 => :mute,
    0x44 => :play,
    0x45 => :stop,
    0x46 => :pause,
    0x47 => :record,
    0x48 => :rewind,
    0x49 => :fast_forward,
    0x4A => :eject,
    0x4B => :forward,
    0x4C => :backward,
    0x60 => :play_function,
    0x61 => :pause_play_function,
    0x65 => :mute_function,
    0x66 => :restore_volume_function,
    0x6B => :power_toggle,
    0x6C => :power_off,
    0x6D => :power_on,
    0x71 => :f1_blue,
    0x72 => :f2_red,
    0x73 => :f3_green,
    0x74 => :f4_yellow,
    0x75 => :f5
  }

  @key_to_code Map.new(@code_to_key, fn {code, key} -> {key, code} end)

  @type key :: atom() | 0..255 | {:unknown, byte()}

  @doc """
  Encodes a symbolic key atom (such as `:volume_up`, `:mute`, `:select`), raw byte,
  or `{:unknown, byte}` into a CEC UI command byte.

  ## Examples

      iex> Cadence.UIKey.encode(:volume_up)
      {:ok, 0x41}

      iex> Cadence.UIKey.encode(:mute)
      {:ok, 0x43}

      iex> Cadence.UIKey.encode({:unknown, 0x7F})
      {:ok, 0x7F}
  """
  @spec encode(key()) :: {:ok, byte()} | {:error, {:unknown_ui_key, term()}}
  def encode({:unknown, code}) when is_integer(code) and code >= 0 and code <= 255,
    do: {:ok, code}

  def encode(code) when is_integer(code) and code >= 0 and code <= 255, do: {:ok, code}

  def encode(key) when is_atom(key) do
    case Map.fetch(@key_to_code, key) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:unknown_ui_key, key}}
    end
  end

  def encode(other), do: {:error, {:unknown_ui_key, other}}

  @doc """
  Decodes a CEC UI command byte into a symbolic key atom, or returns `{:unknown, byte}` for unmapped codes.
  """
  @spec decode(byte()) :: atom() | {:unknown, byte()}
  def decode(code) when is_integer(code) and code >= 0 and code <= 255 do
    Map.get(@code_to_key, code, {:unknown, code})
  end
end

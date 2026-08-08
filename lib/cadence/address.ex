defmodule Cadence.Address do
  @moduledoc """
  HDMI CEC logical addresses (`0..15`) and physical addresses (`a.b.c.d`).
  """

  import Bitwise

  @phys_invalid 0xFFFF
  @phys_regex ~r/\A[0-9a-fA-F]\.[0-9a-fA-F]\.[0-9a-fA-F]\.[0-9a-fA-F]\z/

  @logical_names %{
    0 => :tv,
    1 => :recording_1,
    2 => :recording_2,
    3 => :tuner_1,
    4 => :playback_1,
    5 => :audio_system,
    6 => :tuner_2,
    7 => :tuner_3,
    8 => :playback_2,
    9 => :recording_3,
    10 => :tuner_4,
    11 => :playback_3,
    12 => :backup_1,
    13 => :backup_2,
    14 => :specific,
    15 => :broadcast
  }

  @name_to_logical Map.new(@logical_names, fn {k, v} -> {v, k} end)
                   |> Map.put(:unregistered, 15)

  @type logical :: 0..15
  @type logical_name ::
          :tv
          | :recording_1
          | :recording_2
          | :tuner_1
          | :playback_1
          | :audio_system
          | :tuner_2
          | :tuner_3
          | :playback_2
          | :recording_3
          | :tuner_4
          | :playback_3
          | :backup_1
          | :backup_2
          | :specific
          | :broadcast
          | :unregistered

  @type physical :: {0..15, 0..15, 0..15, 0..15}

  @doc """
  Resolves a logical address integer (`0..15`) or symbolic name (e.g. `:tv`, `:playback_1`, `:broadcast`).

  ## Examples

      iex> Cadence.Address.logical(:tv)
      {:ok, 0}

      iex> Cadence.Address.logical(:audio_system)
      {:ok, 5}

      iex> Cadence.Address.logical(4)
      {:ok, 4}
  """
  @spec logical(logical() | logical_name()) ::
          {:ok, logical()} | {:error, {:invalid_logical_address, term()}}
  def logical(addr) when is_integer(addr) and addr >= 0 and addr <= 15, do: {:ok, addr}

  def logical(name) when is_atom(name) do
    case Map.fetch(@name_to_logical, name) do
      {:ok, addr} -> {:ok, addr}
      :error -> {:error, {:invalid_logical_address, name}}
    end
  end

  def logical(other), do: {:error, {:invalid_logical_address, other}}

  @doc """
  Same as `logical/1` but raises `ArgumentError` on invalid input.
  """
  @spec logical!(logical() | logical_name()) :: logical()
  def logical!(addr) do
    case logical(addr) do
      {:ok, val} -> val
      {:error, reason} -> raise ArgumentError, "invalid CEC logical address: #{inspect(reason)}"
    end
  end

  @doc """
  Returns the symbolic name for a logical address (`0..15`).
  """
  @spec logical_name(logical()) :: logical_name()
  def logical_name(addr) when is_integer(addr) and addr >= 0 and addr <= 15 do
    Map.fetch!(@logical_names, addr)
  end

  @doc """
  Decodes a 16-bit CEC physical address integer (`0x1000` -> `{1, 0, 0, 0}`, `0xFFFF` -> `nil`).

  ## Examples

      iex> Cadence.Address.decode_physical(0x1000)
      {1, 0, 0, 0}

      iex> Cadence.Address.decode_physical(0xFFFF)
      nil
  """
  @spec decode_physical(non_neg_integer()) :: physical() | nil
  def decode_physical(@phys_invalid), do: nil

  def decode_physical(pa) when is_integer(pa) and pa >= 0 and pa <= 0xFFFE do
    {pa >>> 12 &&& 0xF, pa >>> 8 &&& 0xF, pa >>> 4 &&& 0xF, pa &&& 0xF}
  end

  @doc """
  Encodes a physical address tuple, `"a.b.c.d"` string, 16-bit integer, or `nil` into `{:ok, u16}`.

  Returns `{:error, :invalid_physical_address}` on malformed input.

  ## Examples

      iex> Cadence.Address.encode_physical({1, 2, 0, 0})
      {:ok, 0x1200}

      iex> Cadence.Address.encode_physical("1.0.0.0")
      {:ok, 0x1000}

      iex> Cadence.Address.encode_physical(nil)
      {:ok, 0xFFFF}

      iex> Cadence.Address.encode_physical("1.0.0")
      {:error, :invalid_physical_address}
  """
  @spec encode_physical(physical() | String.t() | non_neg_integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, :invalid_physical_address}
  def encode_physical(nil), do: {:ok, @phys_invalid}
  def encode_physical(pa) when is_integer(pa) and pa >= 0 and pa <= 0xFFFF, do: {:ok, pa}

  def encode_physical({a, b, c, d})
      when is_integer(a) and a in 0..15 and
             is_integer(b) and b in 0..15 and
             is_integer(c) and c in 0..15 and
             is_integer(d) and d in 0..15 do
    {:ok, a <<< 12 ||| b <<< 8 ||| c <<< 4 ||| d}
  end

  def encode_physical(str) when is_binary(str) do
    with {:ok, tuple} <- parse_physical(str) do
      encode_physical(tuple)
    end
  end

  def encode_physical(_), do: {:error, :invalid_physical_address}

  @doc """
  Same as `encode_physical/1` but raises `ArgumentError` on invalid input.

  ## Examples

      iex> Cadence.Address.encode_physical!({1, 2, 0, 0})
      0x1200

      iex> Cadence.Address.encode_physical!("1.0.0.0")
      0x1000
  """
  @spec encode_physical!(physical() | String.t() | non_neg_integer() | nil) :: non_neg_integer()
  def encode_physical!(pa) do
    case encode_physical(pa) do
      {:ok, val} -> val
      {:error, _} -> raise ArgumentError, "invalid CEC physical address: #{inspect(pa)}"
    end
  end

  @doc """
  Strictly parses a dotted physical address string such as `"1.0.0.0"` into `{:ok, {1, 0, 0, 0}}`.
  """
  @spec parse_physical(String.t()) :: {:ok, physical()} | {:error, :invalid_physical_address}
  def parse_physical(str) when is_binary(str) do
    if Regex.match?(@phys_regex, str) do
      [a, b, c, d] =
        str
        |> String.split(".")
        |> Enum.map(&String.to_integer(&1, 16))

      {:ok, {a, b, c, d}}
    else
      {:error, :invalid_physical_address}
    end
  end

  def parse_physical(_), do: {:error, :invalid_physical_address}

  @doc """
  Formats a physical address tuple or 16-bit integer as `"a.b.c.d"` (or `"f.f.f.f"` when invalid).
  """
  @spec format_physical(physical() | non_neg_integer() | nil) :: String.t()
  def format_physical(nil), do: "f.f.f.f"

  def format_physical(pa) when is_integer(pa) and pa >= 0 and pa <= 0xFFFF do
    pa |> decode_physical() |> format_physical()
  end

  def format_physical({a, b, c, d})
      when is_integer(a) and a in 0..15 and
             is_integer(b) and b in 0..15 and
             is_integer(c) and c in 0..15 and
             is_integer(d) and d in 0..15 do
    Enum.map_join([a, b, c, d], ".", &String.downcase(Integer.to_string(&1, 16)))
  end
end

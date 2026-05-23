defmodule Cadence.Address do
  @moduledoc """
  HDMI CEC logical addresses (`0..15`) and physical addresses (`a.b.c.d`).
  """

  import Bitwise

  @phys_invalid 0xFFFF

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
  Encodes a physical address tuple or `"a.b.c.d"` string into a 16-bit integer.

  ## Examples

      iex> Cadence.Address.encode_physical({1, 2, 0, 0})
      0x1200

      iex> Cadence.Address.encode_physical("1.0.0.0")
      0x1000
  """
  @spec encode_physical(physical() | String.t() | non_neg_integer() | nil) :: non_neg_integer()
  def encode_physical(nil), do: @phys_invalid
  def encode_physical(pa) when is_integer(pa) and pa >= 0 and pa <= 0xFFFF, do: pa

  def encode_physical({a, b, c, d})
      when a in 0..15 and b in 0..15 and c in 0..15 and d in 0..15 do
    a <<< 12 ||| b <<< 8 ||| c <<< 4 ||| d
  end

  def encode_physical(str) when is_binary(str) do
    case parse_physical(str) do
      {:ok, tuple} -> encode_physical(tuple)
      {:error, _} -> @phys_invalid
    end
  end

  @doc """
  Parses a dotted physical address string such as `"1.0.0.0"` into `{1, 0, 0, 0}`.
  """
  @spec parse_physical(String.t()) :: {:ok, physical()} | {:error, :invalid_physical_address}
  def parse_physical(str) when is_binary(str) do
    with [sa, sb, sc, sd] <- String.split(str, "."),
         {a, ""} <- Integer.parse(sa, 16),
         {b, ""} <- Integer.parse(sb, 16),
         {c, ""} <- Integer.parse(sc, 16),
         {d, ""} <- Integer.parse(sd, 16),
         true <- Enum.all?([a, b, c, d], &(&1 in 0..15)) do
      {:ok, {a, b, c, d}}
    else
      _ -> {:error, :invalid_physical_address}
    end
  end

  @doc """
  Formats a physical address tuple or 16-bit integer as `"a.b.c.d"` (or `"f.f.f.f"` when invalid).
  """
  @spec format_physical(physical() | non_neg_integer() | nil) :: String.t()
  def format_physical(nil), do: "f.f.f.f"

  def format_physical(pa) when is_integer(pa) do
    pa |> decode_physical() |> format_physical()
  end

  def format_physical({a, b, c, d}) do
    Enum.map_join([a, b, c, d], ".", &String.downcase(Integer.to_string(&1, 16)))
  end
end

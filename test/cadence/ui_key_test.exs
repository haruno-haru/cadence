defmodule Cadence.UIKeyTest do
  use ExUnit.Case, async: true
  doctest Cadence.UIKey

  alias Cadence.UIKey

  test "encodes and decodes symbolic remote control keys" do
    for key <- [
          :select,
          :up,
          :down,
          :left,
          :right,
          :back,
          :volume_up,
          :volume_down,
          :mute,
          :play,
          :pause,
          :power_on,
          :power_off
        ] do
      assert {:ok, byte} = UIKey.encode(key)
      assert UIKey.decode(byte) == key
    end
  end

  test "round-trips unknown UI key bytes and rejects out-of-range inputs" do
    for byte <- [0x7F, 0x99, 0xFF] do
      decoded = UIKey.decode(byte)
      assert decoded == {:unknown, byte}
      assert UIKey.encode(decoded) == {:ok, byte}
      assert UIKey.encode(byte) == {:ok, byte}
    end

    for bad <- [
          :not_a_key,
          -1,
          256,
          {:unknown, -1},
          {:unknown, 256},
          {:unknown, :bad},
          "volume_up"
        ] do
      assert {:error, {:unknown_ui_key, ^bad}} = UIKey.encode(bad)
    end
  end
end

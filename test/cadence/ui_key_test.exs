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

    assert UIKey.encode(0x7F) == {:ok, 0x7F}
    assert UIKey.decode(0x7F) == {:unknown, 0x7F}
    assert {:error, {:unknown_ui_key, :not_a_key}} = UIKey.encode(:not_a_key)
  end
end

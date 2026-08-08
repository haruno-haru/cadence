defmodule Cadence.AddressTest do
  use ExUnit.Case, async: true
  doctest Cadence.Address

  alias Cadence.Address

  test "resolves logical address names and validates bounds" do
    assert Address.logical(:tv) == {:ok, 0}
    assert Address.logical(:playback_1) == {:ok, 4}
    assert Address.logical(:audio_system) == {:ok, 5}
    assert Address.logical(:broadcast) == {:ok, 15}
    assert Address.logical(:unregistered) == {:ok, 15}
    assert Address.logical_name(4) == :playback_1
    assert {:error, {:invalid_logical_address, 16}} = Address.logical(16)
    assert {:error, {:invalid_logical_address, -1}} = Address.logical(-1)
    assert {:error, {:invalid_logical_address, :unknown}} = Address.logical(:unknown)
    assert {:error, {:invalid_logical_address, "tv"}} = Address.logical("tv")
  end

  test "strictly parses physical addresses and rejects malformed strings" do
    assert Address.parse_physical("0.0.0.0") == {:ok, {0, 0, 0, 0}}
    assert Address.parse_physical("1.0.0.0") == {:ok, {1, 0, 0, 0}}
    assert Address.parse_physical("2.a.0.1") == {:ok, {2, 10, 0, 1}}
    assert Address.parse_physical("A.B.c.D") == {:ok, {10, 11, 12, 13}}
    assert Address.parse_physical("f.f.f.f") == {:ok, {15, 15, 15, 15}}

    for bad <- [
          "+1.+0.+0.+0",
          "-1.0.0.0",
          "1.0.0",
          "1.0.0.0.0",
          "1.0.0.0\n",
          " 1.0.0.0",
          "1.0.0.0 ",
          "10.0.0.0",
          "g.0.0.0",
          "",
          :not_a_string,
          1234
        ] do
      assert Address.parse_physical(bad) == {:error, :invalid_physical_address},
             "expected #{inspect(bad)} to fail parse_physical/1"
    end
  end

  test "encodes, decodes, and formats physical addresses without silently defaulting on typos" do
    assert Address.encode_physical({2, 10, 0, 1}) == {:ok, 0x2A01}
    assert Address.encode_physical("2.a.0.1") == {:ok, 0x2A01}
    assert Address.encode_physical(0x2A01) == {:ok, 0x2A01}
    assert Address.encode_physical(nil) == {:ok, 0xFFFF}
    assert Address.encode_physical!({2, 10, 0, 1}) == 0x2A01
    assert Address.encode_physical!(nil) == 0xFFFF

    for bad <- ["+1.+0.+0.+0", "1.0.0", "bad", {16, 0, 0, 0}, {-1, 0, 0, 0}, 0x10000, -1, :bad] do
      assert Address.encode_physical(bad) == {:error, :invalid_physical_address}

      assert_raise ArgumentError, fn ->
        Address.encode_physical!(bad)
      end
    end

    assert Address.decode_physical(0x2A01) == {2, 10, 0, 1}
    assert Address.format_physical(0x2A01) == "2.a.0.1"
    assert Address.format_physical(nil) == "f.f.f.f"
    assert Address.decode_physical(0xFFFF) == nil
  end
end

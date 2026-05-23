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
    assert {:error, _} = Address.logical(16)
    assert {:error, _} = Address.logical(:unknown)
  end

  test "encodes, decodes, parses, and formats physical addresses" do
    assert Address.parse_physical("1.0.0.0") == {:ok, {1, 0, 0, 0}}
    assert Address.parse_physical("2.a.0.1") == {:ok, {2, 10, 0, 1}}
    assert Address.encode_physical({2, 10, 0, 1}) == 0x2A01
    assert Address.decode_physical(0x2A01) == {2, 10, 0, 1}
    assert Address.format_physical(0x2A01) == "2.a.0.1"
    assert Address.format_physical(nil) == "f.f.f.f"
    assert Address.decode_physical(0xFFFF) == nil
    assert Address.parse_physical("1.2.3") == {:error, :invalid_physical_address}
  end
end

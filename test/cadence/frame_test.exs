defmodule Cadence.FrameTest do
  use ExUnit.Case, async: true

  alias Cadence.Frame

  test "encodes and decodes 1-byte polling frames" do
    frame = Frame.poll(:playback_1, :tv)
    assert frame.initiator == 4
    assert frame.destination == 0
    assert frame.opcode == nil
    assert {:ok, <<0x40>>} = Frame.encode(frame)
    assert {:ok, decoded} = Frame.decode(<<0x40>>)
    assert decoded == frame
    refute Frame.broadcast?(frame)
  end

  test "encodes and decodes command frames and rejects oversized payloads" do
    assert {:ok, frame} = Frame.new(:playback_1, :broadcast, 0x82, <<0x10, 0x00>>)
    assert Frame.broadcast?(frame)
    assert {:ok, <<0x4F, 0x82, 0x10, 0x00>>} = Frame.encode(frame)
    assert {:ok, ^frame} = Frame.decode(<<0x4F, 0x82, 0x10, 0x00>>)

    too_big = :binary.copy(<<0xAA>>, 15)
    assert {:error, :frame_too_large} = Frame.new(4, 0, 0x47, too_big)
    assert {:error, :invalid_frame} = Frame.decode(<<>>)
    assert {:error, :invalid_frame} = Frame.decode(:binary.copy(<<0>>, 17))
  end
end

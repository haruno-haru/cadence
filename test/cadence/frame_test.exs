defmodule Cadence.FrameTest do
  use ExUnit.Case, async: true

  alias Cadence.Frame

  test "encodes and decodes 1-byte polling frames cleanly" do
    assert {:ok, frame} = Frame.poll(:playback_1, :tv)
    assert Frame.poll!(:playback_1, :tv) == frame
    assert frame.initiator == 4
    assert frame.destination == 0
    assert frame.opcode == nil
    assert {:ok, <<0x40>>} = Frame.encode(frame)
    assert {:ok, decoded} = Frame.decode(<<0x40>>)
    assert decoded == frame
    refute Frame.broadcast?(frame)

    assert {:error, {:invalid_logical_address, :bogus}} = Frame.poll(:bogus, :tv)
    assert {:error, {:invalid_logical_address, 99}} = Frame.poll(:tv, 99)

    assert_raise ArgumentError, fn ->
      Frame.poll!(:bogus, :tv)
    end
  end

  test "encodes and decodes command frames and returns errors on invalid inputs without raising" do
    assert {:ok, frame} = Frame.new(:playback_1, :broadcast, 0x82, <<0x10, 0x00>>)
    assert Frame.broadcast?(frame)
    assert {:ok, <<0x4F, 0x82, 0x10, 0x00>>} = Frame.encode(frame)
    assert {:ok, ^frame} = Frame.decode(<<0x4F, 0x82, 0x10, 0x00>>)

    too_big = :binary.copy(<<0xAA>>, 15)
    assert {:error, :frame_too_large} = Frame.new(4, 0, 0x47, too_big)
    assert {:error, {:invalid_opcode, 256}} = Frame.new(4, 0, 256)
    assert {:error, {:invalid_opcode, -1}} = Frame.new(4, 0, -1)
    assert {:error, {:invalid_opcode, :bad}} = Frame.new(4, 0, :bad)
    assert {:error, {:invalid_operands, :not_bin}} = Frame.new(4, 0, 0x44, :not_bin)
    assert {:error, {:invalid_logical_address, :bad}} = Frame.new(:bad, 0, 0x36)
    assert {:error, :invalid_frame} = Frame.decode(<<>>)
    assert {:error, :invalid_frame} = Frame.decode(:binary.copy(<<0>>, 17))
  end

  test "implements Inspect cleanly for poll and command frames" do
    assert {:ok, poll_frame} = Frame.poll(:playback_1, :tv)
    assert inspect(poll_frame) == "#Cadence.Frame<4(playback_1) -> 0(tv) POLL>"

    assert {:ok, cmd_frame} = Frame.new(:playback_1, :tv, 0x36)
    assert inspect(cmd_frame) == "#Cadence.Frame<4(playback_1) -> 0(tv) 0x36>"

    assert {:ok, data_frame} = Frame.new(:playback_1, :broadcast, 0x82, <<0x10, 0x00>>)
    assert inspect(data_frame) == "#Cadence.Frame<4(playback_1) -> 15(broadcast) 0x82 1000>"
  end
end

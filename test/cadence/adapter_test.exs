defmodule Cadence.AdapterTest do
  use ExUnit.Case, async: true

  alias Cadence.{Adapter, Frame}

  defp fake_adapter do
    %Adapter{
      ref: make_ref(),
      path: "/dev/cec0",
      caps: %{driver: "vivid", name: "cec0", available_log_addrs: 4, capabilities: []}
    }
  end

  test "encodes and decodes adapter modes symmetrically" do
    named_modes = [
      :none,
      :initiator,
      :initiator_follower,
      :exclusive,
      :exclusive_passthru,
      :monitor,
      :monitor_all
    ]

    for mode <- named_modes do
      assert {:ok, raw} = Adapter.encode_mode(mode)
      decoded = Adapter.decode_mode(raw)
      assert decoded.mode == mode
      assert decoded.raw == raw
    end

    assert %{mode: :initiator_follower, initiator: :shared, follower: :shared, raw: 0x11} =
             Adapter.decode_mode(0x11)

    assert %{mode: :exclusive, initiator: :exclusive, follower: :exclusive, raw: 0x22} =
             Adapter.decode_mode(0x22)

    assert %{mode: :monitor_all, initiator: :none, follower: :monitor_all, raw: 0xF0} =
             Adapter.decode_mode(0xF0)

    assert {:error, {:invalid_mode, :bogus}} = Adapter.encode_mode(:bogus)
    assert {:error, {:invalid_mode, -1}} = Adapter.encode_mode(-1)
  end

  test "validates configure, transmit, receive, and address options without raising" do
    adap = fake_adapter()
    {:ok, frame} = Frame.new(4, 0, 0x36)

    assert {:error, {:invalid_device_type, :bogus}} =
             Adapter.configure(adap, device_type: :bogus)

    assert {:error, :too_many_logical_addresses} =
             Adapter.configure(adap,
               device_type: [:playback, :tuner, :recording, :audio_system, :specific]
             )

    assert {:error, {:invalid_cec_version, :v9_9}} =
             Adapter.configure(adap, cec_version: :v9_9)

    assert {:error, {:invalid_vendor_id, 0x1000000}} =
             Adapter.configure(adap, vendor_id: 0x1000000)

    assert {:error, {:invalid_osd_name, 123}} =
             Adapter.configure(adap, osd_name: 123)

    assert {:error, {:invalid_reply_opcode, 256}} = Adapter.transmit(adap, frame, reply: 256)
    assert {:error, {:invalid_reply_opcode, -1}} = Adapter.transmit(adap, frame, reply: -1)
    assert {:error, {:invalid_timeout, -10}} = Adapter.transmit(adap, frame, timeout: -10)
    assert {:error, {:invalid_flags, -1}} = Adapter.transmit(adap, frame, flags: -1)

    assert {:error, {:invalid_timeout, -1}} = Adapter.receive_frame(adap, -1)
    assert {:error, {:invalid_timeout, 60_001}} = Adapter.receive_frame(adap, 60_001)
    assert {:error, {:invalid_timeout, :infinity}} = Adapter.receive_frame(adap, :infinity)

    assert {:error, {:invalid_mode, :bogus}} = Adapter.set_mode(adap, :bogus)
    assert {:error, :invalid_physical_address} = Adapter.set_physical_address(adap, "1.0.0")
    assert {:error, {:invalid_path, :not_bin}} = Adapter.open(:not_bin)
    assert {:error, {:invalid_options, :bad}} = Adapter.open("/dev/cec0", :bad)
  end

  test "implements Inspect cleanly for Cadence.Adapter" do
    adap = fake_adapter()
    assert inspect(adap) == ~s(#Cadence.Adapter</dev/cec0 driver="vivid" name="cec0">)
  end

  test "NIF open rejects embedded NUL bytes and missing devices cleanly on Linux" do
    if Cadence.available?() do
      assert Cadence.load_error() == nil
      assert {:error, :einval} = Adapter.open("/dev/cec0\0extra")
      assert {:error, :einval} = Adapter.open("")
      assert {:error, :enoent} = Adapter.open("/dev/cec999999")
    else
      assert Cadence.load_error() != nil
      assert {:error, :nif_not_loaded} = Adapter.open("/dev/cec0")
    end
  end
end

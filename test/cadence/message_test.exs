defmodule Cadence.MessageTest do
  use ExUnit.Case, async: true

  alias Cadence.{Frame, Message}

  test "round-trips standard CEC 1.4/2.0 commands including ARC and routing information" do
    cases = [
      :poll,
      :image_view_on,
      :text_view_on,
      :standby,
      :give_osd_name,
      {:set_osd_name, "CadenceBox"},
      :give_device_vendor_id,
      {:device_vendor_id, 0x000C03},
      :give_device_power_status,
      {:report_power_status, :on},
      {:report_power_status, :standby},
      :get_cec_version,
      {:cec_version, :v2_0},
      :give_physical_address,
      {:report_physical_address, {1, 0, 0, 0}, :playback},
      {:active_source, {1, 2, 0, 0}},
      {:inactive_source, {1, 2, 0, 0}},
      {:set_stream_path, {2, 0, 0, 0}},
      {:routing_change, {1, 0, 0, 0}, {2, 0, 0, 0}},
      {:routing_information, {2, 1, 0, 0}},
      :request_active_source,
      {:user_control_pressed, :volume_up},
      {:user_control_pressed, {:unknown, 0x7F}},
      :user_control_released,
      :give_audio_status,
      {:report_audio_status, 65, false},
      {:report_audio_status, 0, true},
      {:report_audio_status, {:unknown, 127}, false},
      :give_system_audio_mode_status,
      {:set_system_audio_mode, true},
      {:system_audio_mode_status, false},
      {:system_audio_mode_request, {1, 0, 0, 0}},
      {:system_audio_mode_request, nil},
      {:set_menu_language, "eng"},
      {:feature_abort, 0x44, :refused},
      :initiate_arc,
      :report_arc_initiated,
      :report_arc_terminated,
      :request_arc_initiation,
      :request_arc_termination,
      :terminate_arc,
      {:raw, 0xFE, <<1, 2, 3>>}
    ]

    for msg <- cases do
      assert {:ok, frame} = Message.encode(:playback_1, :tv, msg)
      assert {:ok, raw} = Frame.encode(frame)
      assert {:ok, decoded_frame} = Frame.decode(raw)
      assert Message.decode(decoded_frame) == msg
    end
  end

  test "maps :specific device type to 7 and rejects invalid enum values on encode" do
    assert {:ok, %Frame{operands: <<0x10, 0x00, 7>>}} =
             Message.encode(4, 15, {:report_physical_address, {1, 0, 0, 0}, :specific})

    assert {:error, {:invalid_power_status, :bogus}} =
             Message.encode(4, 0, {:report_power_status, :bogus})

    assert {:error, {:invalid_power_status, 256}} =
             Message.encode(4, 0, {:report_power_status, 256})

    assert {:error, {:invalid_cec_version, :v9_9}} =
             Message.encode(4, 0, {:cec_version, :v9_9})

    assert {:error, {:invalid_device_type, :bogus}} =
             Message.encode(4, 15, {:report_physical_address, {1, 0, 0, 0}, :bogus})

    assert {:error, {:invalid_abort_reason, :bogus}} =
             Message.encode(4, 0, {:feature_abort, 0x44, :bogus})

    assert {:error, {:invalid_opcode, 999}} =
             Message.encode(4, 0, {:feature_abort, 999, :refused})

    assert {:error, :invalid_physical_address} =
             Message.encode(4, 15, {:active_source, "1.0.0"})

    assert {:error, :invalid_physical_address} =
             Message.encode(4, 15, {:routing_change, "+1.+0.+0.+0", {1, 0, 0, 0}})

    assert {:error, :invalid_physical_address} =
             Message.encode(4, 15, {:routing_information, "bad"})

    assert {:error, {:invalid_audio_status, {105, false}}} =
             Message.encode(4, 0, {:report_audio_status, 105, false})

    assert {:error, {:invalid_vendor_id, 0x1000000}} =
             Message.encode(4, 15, {:device_vendor_id, 0x1000000})
  end

  test "sanitizes OSD names to printable ASCII max 14 bytes without splitting UTF-8" do
    assert {:ok, frame} = Message.encode(4, 0, {:set_osd_name, "VeryLongDeviceName12345"})
    assert {:set_osd_name, "VeryLongDevice"} = Message.decode(frame)

    assert {:ok, frame2} = Message.encode(4, 0, {:set_osd_name, "TV\x00\n日本語 1234567890"})
    assert {:set_osd_name, "TV 1234567890"} = Message.decode(frame2)

    assert {:ok, frame3} = Message.encode(4, 0, {:set_osd_name, "1234567890123é"})
    assert {:set_osd_name, "1234567890123"} = Message.decode(frame3)

    assert {:ok, frame4} = Message.encode(4, 0, {:set_osd_name, <<0xFF, 0xFE, "OK", 0x7F>>})
    assert {:set_osd_name, "OK"} = Message.decode(frame4)
  end

  test "enforces strict empty operands on 0-operand query opcodes and handles out-of-range audio volume" do
    for opcode <- [
          0x04,
          0x0D,
          0x36,
          0x45,
          0x46,
          0x71,
          0x7D,
          0x83,
          0x85,
          0x8C,
          0x8F,
          0x91,
          0x9F,
          0xC0,
          0xC5
        ] do
      assert {:ok, frame} = Frame.new(0, 4, opcode, <<0xAA>>)
      assert Message.decode(frame) == {:raw, opcode, <<0xAA>>}
    end

    assert {:ok, vol_unknown} = Frame.new(5, 0, 0x7A, <<0x7F>>)
    assert Message.decode(vol_unknown) == {:report_audio_status, {:unknown, 127}, false}

    assert {:ok, vol_muted_unknown} = Frame.new(5, 0, 0x7A, <<0xE5>>)
    assert Message.decode(vol_muted_unknown) == {:report_audio_status, {:unknown, 101}, true}
  end

  test "maps expected query and ARC reply opcodes" do
    assert Message.expected_reply_opcode(:give_osd_name) == 0x47
    assert Message.expected_reply_opcode(:give_device_power_status) == 0x90
    assert Message.expected_reply_opcode(:give_audio_status) == 0x7A
    assert Message.expected_reply_opcode(:initiate_arc) == 0xC1
    assert Message.expected_reply_opcode(:terminate_arc) == 0xC2
    assert Message.expected_reply_opcode(:standby) == 0
  end
end

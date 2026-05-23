defmodule Cadence.MessageTest do
  use ExUnit.Case, async: true

  alias Cadence.{Frame, Message}

  test "round-trips standard CEC 1.4/2.0 commands cleanly" do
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
      :request_active_source,
      {:user_control_pressed, :volume_up},
      :user_control_released,
      :give_audio_status,
      {:report_audio_status, 65, false},
      {:report_audio_status, 0, true},
      :give_system_audio_mode_status,
      {:set_system_audio_mode, true},
      {:system_audio_mode_status, false},
      {:system_audio_mode_request, {1, 0, 0, 0}},
      {:system_audio_mode_request, nil},
      {:set_menu_language, "eng"},
      {:feature_abort, 0x44, :refused},
      {:raw, 0xFE, <<1, 2, 3>>}
    ]

    for msg <- cases do
      assert {:ok, frame} = Message.encode(:playback_1, :tv, msg)
      assert {:ok, raw} = Frame.encode(frame)
      assert {:ok, decoded_frame} = Frame.decode(raw)
      assert Message.decode(decoded_frame) == msg
    end
  end

  test "truncates OSD names over 14 bytes and maps expected query reply opcodes" do
    assert {:ok, frame} = Message.encode(4, 0, {:set_osd_name, "VeryLongDeviceName12345"})
    assert {:set_osd_name, "VeryLongDevice"} = Message.decode(frame)

    assert Message.expected_reply_opcode(:give_osd_name) == 0x47
    assert Message.expected_reply_opcode(:give_device_power_status) == 0x90
    assert Message.expected_reply_opcode(:give_audio_status) == 0x7A
    assert Message.expected_reply_opcode(:standby) == 0
  end
end

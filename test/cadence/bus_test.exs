defmodule Cadence.BusTest do
  use ExUnit.Case, async: true

  alias Cadence.Bus

  test "derives distinct child_spec IDs from :name or :device and delegates from Cadence" do
    spec_default = Bus.child_spec([])
    assert spec_default.id == Cadence.Bus
    assert spec_default.start == {Cadence.Bus, :start_link, [[]]}

    spec_dev0 = Bus.child_spec(device: "/dev/cec0")
    spec_dev1 = Bus.child_spec(device: "/dev/cec1")
    assert spec_dev0.id == "/dev/cec0"
    assert spec_dev1.id == "/dev/cec1"
    assert spec_dev0.id != spec_dev1.id

    spec_named = Bus.child_spec(name: :living_room_cec, device: "/dev/cec0")
    assert spec_named.id == :living_room_cec
    assert Cadence.child_spec(name: :living_room_cec, device: "/dev/cec0") == spec_named
  end

  test "validates arguments in caller before touching the GenServer" do
    # Use a dummy unregistered name so any accidental GenServer.call would raise :noproc
    dummy = :cadence_nonexistent_bus_for_validation_test

    assert_raise FunctionClauseError, fn -> apply(Bus, :subscribe, [dummy, :not_a_pid]) end
    assert_raise FunctionClauseError, fn -> apply(Bus, :unsubscribe, [dummy, :not_a_pid]) end

    assert {:error, {:invalid_power_status, :bogus}} = Bus.set_power_status(dummy, :bogus)

    assert {:error, {:invalid_logical_address, :bogus_dest}} =
             Bus.send_message(dummy, :bogus_dest, :standby)

    assert {:error, {:invalid_power_status, :bogus}} =
             Bus.send_message(dummy, :tv, {:report_power_status, :bogus})

    assert {:error, {:invalid_reply_opcode, 300}} =
             Bus.send_message(dummy, :tv, :give_osd_name, reply: 300)

    assert {:error, {:no_expected_reply, :standby}} = Bus.query(dummy, :tv, :standby)
    assert {:error, {:unknown_ui_key, :not_a_key}} = Bus.send_key(dummy, :tv, :not_a_key)
    assert {:error, {:invalid_hold_ms, -5}} = Bus.send_key(dummy, :tv, :volume_up, hold_ms: -5)

    assert {:error, {:invalid_hold_ms, 60_001}} =
             Bus.send_key(dummy, :tv, :volume_up, hold_ms: 60_001)

    assert {:error, {:invalid_timeout, 0}} = Bus.scan_topology(dummy, timeout: 0)

    assert {:error, {:invalid_overall_timeout, -1}} =
             Bus.scan_topology(dummy, overall_timeout: -1)

    assert {:error, {:invalid_logical_address, :bad}} = Bus.scan_topology(dummy, initiator: :bad)
    assert {:error, {:invalid_timeout, -1}} = Bus.wake_and_activate(dummy, timeout: -1)
  end

  test "interprets TX and RX results honestly into Elixir error tuples" do
    ok_tx = %{
      tx_ok: true,
      tx_nacked: false,
      tx_status: [:ok],
      rx_ok: false,
      rx_status: [],
      reply_message: nil
    }

    assert {:ok, ^ok_tx} = Bus.interpret_tx_result(ok_tx, false)

    nack_tx = %{ok_tx | tx_ok: false, tx_nacked: true, tx_status: [:nack]}
    assert {:error, :nack} = Bus.interpret_tx_result(nack_tx, false)

    arb_tx = %{ok_tx | tx_ok: false, tx_status: [:arb_lost, :max_retries]}

    assert {:error, {:tx_failed, [:arb_lost, :max_retries]}} =
             Bus.interpret_tx_result(arb_tx, false)

    reply_ok = %{
      ok_tx
      | rx_ok: true,
        rx_status: [:ok],
        reply_message: {:report_power_status, :on}
    }

    assert {:ok, ^reply_ok} = Bus.interpret_tx_result(reply_ok, true)

    reply_timeout = %{ok_tx | rx_ok: false, rx_status: [:timeout], reply_message: nil}
    assert {:error, :timeout} = Bus.interpret_tx_result(reply_timeout, true)

    reply_abort = %{
      ok_tx
      | rx_ok: false,
        rx_status: [:feature_abort],
        reply_message: {:feature_abort, 0x46, :refused}
    }

    assert {:error, {:feature_abort, 0x46, :refused}} = Bus.interpret_tx_result(reply_abort, true)
  end

  test "pick_logical_address resets cleanly when no valid logical address is present" do
    assert Bus.pick_logical_address([4], nil) == 4
    assert Bus.pick_logical_address([255], nil) == nil
    assert Bus.pick_logical_address([], nil) == nil
    assert Bus.pick_logical_address([255, 8], nil) == 8
  end
end

# Cadence

Linux HDMI CEC (Consumer Electronics Control) protocol and OTP bus library for Elixir.

`Cadence` talks directly to the Linux kernel CEC UAPI (`<linux/cec.h>`) through a minimal C NIF with zero `libcec` dependency and zero Nerves coupling. It works identically on standard Linux distributions (Debian, Ubuntu, Armbian, Raspberry Pi OS) and Nerves targets.

## Features

- **Pure Linux CEC UAPI NIF**: Zero external shared library dependencies (`libc.so.6` only); safe NIF resource destructors and lock-free `enif_select` teardown close descriptors without leaks or deadlocks.
- **Full Pure-Elixir CEC 1.4 / 2.0 Codec**: Encodes and decodes raw 1..16-byte CEC frames, physical/logical addresses, One Touch Play, Active Source, Standby, System Audio Control, OSD names, Vendor IDs, Power Status, Feature Abort, and remote control UI key commands.
- **Supervised OTP `Cadence.Bus` GenServer**: Claims logical addresses automatically, tracks HPD `STATE_CHANGE` events, dispatches incoming remote control presses and frames to subscribed processes via `enif_select`, and optionally auto-responds to standard CEC discovery queries.
- **Topology Scanner**: Polls logical addresses `0..14` and queries OSD name, vendor ID, power status, and CEC version for every device on the HDMI bus.

## Installation

Add `cadence` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:cadence, "~> 0.1.0"}
  ]
end
```

On non-Linux hosts (such as macOS), the native Linux NIF build is skipped automatically so the pure-Elixir CEC codec and test suite run everywhere.

## Usage

```elixir
{:ok, bus} = Cadence.Bus.start_link(device: "/dev/cec0", osd_name: "Cadence")
:ok = Cadence.Bus.subscribe(bus)

# Wake TV and switch HDMI input to this device
{:ok, _} = Cadence.Bus.wake_and_activate(bus)

# Send remote-control volume commands to an audio receiver or TV
{:ok, _} = Cadence.Bus.volume_up(bus, :audio_system)
{:ok, _} = Cadence.Bus.mute(bus, :tv)

# Discover connected CEC devices
{:ok, devices} = Cadence.Bus.scan_topology(bus)
```

## License

MIT. See [LICENSE](LICENSE).

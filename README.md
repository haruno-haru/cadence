# Cadence

Linux HDMI CEC (Consumer Electronics Control) protocol and OTP bus library for Elixir.

`Cadence` talks directly to the Linux kernel CEC UAPI (`<linux/cec.h>`) through a minimal C NIF with zero `libcec` dependency and zero Nerves coupling. It works identically on standard Linux distributions (Debian, Ubuntu, Armbian, Raspberry Pi OS) and Nerves targets.

## Features

- **Pure Linux CEC UAPI NIF**: Zero external shared library dependencies (`libc.so.6` only); dirty-IO scheduled ioctls, refcounted file descriptor lifecycle, and an event-driven `POLLIN | POLLPRI` + `eventfd` watcher thread with automatic NIF process-monitor cleanup on crash or `:kill`.
- **Full Pure-Elixir CEC 1.4 / 2.0 Codec**: Encodes and decodes raw 1..16-byte CEC frames, physical/logical addresses, One Touch Play, Active Source, Standby, Routing Control, System Audio Control, Audio Return Channel (ARC), OSD names, Vendor IDs, Power Status, Feature Abort, and remote control UI key commands.
- **Supervised OTP `Cadence.Bus` GenServer**: Claims logical addresses automatically, tracks HPD `STATE_CHANGE` events immediately via `POLLPRI`, dispatches incoming frames and kernel events to subscribed processes, optionally auto-responds to standard CEC discovery queries, and supports non-blocking topology scans.
- **Topology Scanner**: Probes logical addresses `0..14` step-by-step without freezing incoming frame handling and queries OSD name, vendor ID, power status, and CEC version for every device on the HDMI bus.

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
{:ok, bus} = Cadence.start_link(device: "/dev/cec0", osd_name: "Cadence", subscribers: [self()])

# Inspect adapter and bus state
{:ok, info} = Cadence.Bus.info(bus)

# Wake TV and switch HDMI input to this device
{:ok, _} = Cadence.Bus.wake_and_activate(bus)

# Query remote device power status and OSD name
{:ok, power} = Cadence.Bus.power_status(bus, :tv)
{:ok, name} = Cadence.Bus.osd_name(bus, :tv)

# Send remote-control volume commands to an audio receiver or TV
{:ok, _} = Cadence.Bus.volume_up(bus, :audio_system)
{:ok, _} = Cadence.Bus.mute(bus, :tv)

# Discover connected CEC devices without blocking incoming events
{:ok, devices} = Cadence.Bus.scan_topology(bus)
```

Subscribers receive:

- `{:cadence, bus_pid, {:frame, %{frame: frame, message: msg, from: role, to: role, rx_ts_ns: ts}}}`
- `{:cadence, bus_pid, {:event, event_map}}`

## License

MIT. See [LICENSE](LICENSE).

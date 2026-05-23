defmodule Cadence do
  @moduledoc """
  Linux HDMI CEC (Consumer Electronics Control) protocol and OTP bus library for Elixir.

  `Cadence` talks directly to the Linux kernel CEC UAPI (`<linux/cec.h>`) via a
  minimal C NIF with zero `libcec` dependency and zero Nerves coupling, so it
  works identically on Nerves targets and standard Linux distributions.

  ## Quick Start

      {:ok, bus} = Cadence.Bus.start_link(device: "/dev/cec0", osd_name: "LivingRoom")
      :ok = Cadence.Bus.subscribe(bus)
      {:ok, _} = Cadence.Bus.wake_and_activate(bus)
      {:ok, _} = Cadence.Bus.volume_up(bus, :audio_system)
      {:ok, devices} = Cadence.Bus.scan_topology(bus)
  """

  alias Cadence.{Adapter, Address, NIF}

  @doc """
  Returns `true` when the Linux CEC NIF is loaded and available.
  """
  @spec available?() :: boolean()
  def available?, do: NIF.loaded?()

  @doc """
  Lists available `/dev/cec*` adapter paths sorted numerically.
  """
  @spec adapters(String.t()) :: [String.t()]
  def adapters(dev_dir \\ "/dev") do
    Path.join(dev_dir, "cec*")
    |> Path.wildcard()
    |> Enum.filter(&Regex.match?(~r/\/cec\d+$/, &1))
    |> Enum.sort_by(fn path ->
      path |> Path.basename() |> String.trim_leading("cec") |> String.to_integer()
    end)
  end

  @doc """
  Opens a low-level CEC adapter handle. Delegates to `Cadence.Adapter.open/2`.
  """
  @spec open(String.t(), keyword()) :: {:ok, Adapter.t()} | {:error, term()}
  def open(path \\ "/dev/cec0", opts \\ []), do: Adapter.open(path, opts)

  @doc """
  Closes a low-level CEC adapter handle. Delegates to `Cadence.Adapter.close/1`.
  """
  @spec close(Adapter.t()) :: :ok
  def close(%Adapter{} = adap), do: Adapter.close(adap)

  @doc """
  Returns a concise summary of a `/dev/cecN` adapter without claiming logical addresses.
  """
  @spec inspect_adapter(String.t()) :: {:ok, map()} | {:error, term()}
  def inspect_adapter(path \\ "/dev/cec0") do
    with {:ok, adap} <- open(path, mode: :none) do
      try do
        with {:ok, phys_addr} <- Adapter.physical_address(adap),
             {:ok, log_addrs} <- Adapter.logical_addresses(adap) do
          conn_info =
            case Adapter.connector_info(adap) do
              {:ok, info} -> info
              {:error, _} -> nil
            end

          {:ok,
           %{
             path: path,
             driver: adap.caps.driver,
             name: adap.caps.name,
             capabilities: adap.caps.capabilities,
             available_log_addrs: adap.caps.available_log_addrs,
             physical_address: phys_addr,
             physical_address_str: Address.format_physical(phys_addr),
             logical_addresses: log_addrs,
             connector_info: conn_info
           }}
        end
      after
        close(adap)
      end
    end
  end
end

defmodule Cadence.NIF do
  @moduledoc false

  @on_load :load_nif

  @doc false
  def load_nif do
    path = Application.app_dir(:cadence, "priv/cadence_nif")

    case :erlang.load_nif(String.to_charlist(path), 0) do
      :ok ->
        :persistent_term.put({__MODULE__, :loaded}, true)
        :persistent_term.put({__MODULE__, :load_error}, nil)
        :ok

      {:error, reason} ->
        :persistent_term.put({__MODULE__, :loaded}, false)
        :persistent_term.put({__MODULE__, :load_error}, reason)
        :ok
    end
  end

  @doc false
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get({__MODULE__, :loaded}, false)

  @doc false
  @spec load_error() :: term() | nil
  def load_error, do: :persistent_term.get({__MODULE__, :load_error}, nil)

  def adapter_open(_path, _mode), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_close(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_caps(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_get_mode(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_set_mode(_adap, _mode), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_get_phys_addr(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_set_phys_addr(_adap, _pa), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_get_log_addrs(_adap), do: :erlang.nif_error(:nif_not_loaded)

  def adapter_set_log_addrs(_adap, _ver, _vendor, _flags, _osd, _entries),
    do: :erlang.nif_error(:nif_not_loaded)

  def adapter_get_connector_info(_adap), do: :erlang.nif_error(:nif_not_loaded)

  def adapter_transmit(_adap, _msg, _reply, _timeout, _flags),
    do: :erlang.nif_error(:nif_not_loaded)

  def adapter_receive(_adap, _timeout), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_dequeue_event(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_watch_start(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_watch_arm(_adap), do: :erlang.nif_error(:nif_not_loaded)
  def adapter_watch_stop(_adap), do: :erlang.nif_error(:nif_not_loaded)
end

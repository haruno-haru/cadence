defmodule Cadence.Frame do
  @moduledoc """
  Raw HDMI CEC frame representation (1 to 16 bytes on the wire).

  A 1-byte frame (`opcode: nil`) is a CEC Polling Message; frames of 2 to 16 bytes
  carry an 8-bit `opcode` and 0 to 14 bytes of `operands`.
  """

  import Bitwise

  alias Cadence.Address

  @max_msg_size 16

  @enforce_keys [:initiator, :destination]
  defstruct [:initiator, :destination, :opcode, operands: <<>>, raw: nil]

  @type t :: %__MODULE__{
          initiator: Address.logical(),
          destination: Address.logical(),
          opcode: byte() | nil,
          operands: binary(),
          raw: binary() | nil
        }

  @doc """
  Builds a 1-byte CEC polling frame.
  """
  @spec poll(
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name()
        ) :: {:ok, t()} | {:error, term()}
  def poll(initiator, destination) do
    with {:ok, init} <- Address.logical(initiator),
         {:ok, dest} <- Address.logical(destination) do
      raw = <<init <<< 4 ||| dest>>

      {:ok,
       %__MODULE__{initiator: init, destination: dest, opcode: nil, operands: <<>>, raw: raw}}
    end
  end

  @doc """
  Same as `poll/2` but raises `ArgumentError` on invalid logical addresses.
  """
  @spec poll!(
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name()
        ) :: t()
  def poll!(initiator, destination) do
    case poll(initiator, destination) do
      {:ok, frame} -> frame
      {:error, reason} -> raise ArgumentError, "invalid CEC poll frame: #{inspect(reason)}"
    end
  end

  @doc """
  Builds a command frame with `opcode` and optional `operands` binary.
  """
  @spec new(
          Address.logical() | Address.logical_name(),
          Address.logical() | Address.logical_name(),
          byte(),
          binary()
        ) :: {:ok, t()} | {:error, term()}
  def new(initiator, destination, opcode, operands \\ <<>>)

  def new(initiator, destination, opcode, operands)
      when is_integer(opcode) and opcode in 0..255 and is_binary(operands) do
    with {:ok, init} <- Address.logical(initiator),
         {:ok, dest} <- Address.logical(destination) do
      if byte_size(operands) + 2 > @max_msg_size do
        {:error, :frame_too_large}
      else
        raw = <<init <<< 4 ||| dest, opcode, operands::binary>>

        {:ok,
         %__MODULE__{
           initiator: init,
           destination: dest,
           opcode: opcode,
           operands: operands,
           raw: raw
         }}
      end
    end
  end

  def new(_initiator, _destination, opcode, _operands)
      when not (is_integer(opcode) and opcode in 0..255) do
    {:error, {:invalid_opcode, opcode}}
  end

  def new(_initiator, _destination, _opcode, operands) do
    {:error, {:invalid_operands, operands}}
  end

  @doc """
  Encodes a `%Cadence.Frame{}` into its raw wire binary (1..16 bytes).
  """
  @spec encode(t()) :: {:ok, binary()} | {:error, term()}
  def encode(%__MODULE__{initiator: init, destination: dest, opcode: nil, operands: <<>>})
      when is_integer(init) and init in 0..15 and is_integer(dest) and dest in 0..15 do
    {:ok, <<init <<< 4 ||| dest>>}
  end

  def encode(%__MODULE__{initiator: init, destination: dest, opcode: op, operands: operands})
      when is_integer(init) and init in 0..15 and is_integer(dest) and dest in 0..15 and
             is_integer(op) and op in 0..255 and is_binary(operands) do
    if byte_size(operands) + 2 > @max_msg_size do
      {:error, :frame_too_large}
    else
      {:ok, <<init <<< 4 ||| dest, op, operands::binary>>}
    end
  end

  def encode(_), do: {:error, :invalid_frame}

  @doc """
  Decodes a raw 1..16-byte CEC wire binary into a `%Cadence.Frame{}`.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid_frame}
  def decode(<<header::unsigned-8>> = raw) do
    {:ok,
     %__MODULE__{
       initiator: header >>> 4 &&& 0xF,
       destination: header &&& 0xF,
       opcode: nil,
       operands: <<>>,
       raw: raw
     }}
  end

  def decode(<<header::unsigned-8, opcode::unsigned-8, operands::binary>> = raw)
      when byte_size(raw) <= @max_msg_size do
    {:ok,
     %__MODULE__{
       initiator: header >>> 4 &&& 0xF,
       destination: header &&& 0xF,
       opcode: opcode,
       operands: operands,
       raw: raw
     }}
  end

  def decode(_), do: {:error, :invalid_frame}

  @doc """
  Returns `true` if the frame is addressed to broadcast (`15` / `:broadcast`).
  """
  @spec broadcast?(t()) :: boolean()
  def broadcast?(%__MODULE__{destination: 15}), do: true
  def broadcast?(_), do: false
end

defimpl Inspect, for: Cadence.Frame do
  alias Cadence.Address

  def inspect(%Cadence.Frame{} = frame, _opts) do
    init = format_addr(frame.initiator)
    dest = format_addr(frame.destination)

    body =
      case frame.opcode do
        nil ->
          "POLL"

        op when is_integer(op) and op in 0..255 ->
          op_hex = "0x" <> (op |> Integer.to_string(16) |> String.pad_leading(2, "0"))

          if is_binary(frame.operands) and byte_size(frame.operands) > 0 do
            "#{op_hex} #{Base.encode16(frame.operands, case: :upper)}"
          else
            op_hex
          end

        other ->
          Kernel.inspect(other)
      end

    "#Cadence.Frame<#{init} -> #{dest} #{body}>"
  end

  defp format_addr(addr) when is_integer(addr) and addr in 0..15 do
    "#{addr}(#{Address.logical_name(addr)})"
  end

  defp format_addr(other), do: Kernel.inspect(other)
end

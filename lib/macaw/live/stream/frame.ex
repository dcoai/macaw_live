defmodule Macaw.Live.Stream.Frame do
  @moduledoc """
  One binary frame of the stream (spec/05 §9.2): a header naming the cell instance, the
  drawing token, the segment key, the frame's sequence and the length of the bytes, then
  the segment's raw bytes, never base64.

      <<ilen::8, instance::binary-size(ilen),
        tlen::8, token::binary-size(tlen),
        klen::8, key::binary-size(klen),
        seq::32, length::32,
        bytes::binary-size(length)>>

  Every integer is unsigned and big-endian; the instance, the token and the key are UTF-8
  strings of 1 to 255 bytes; `seq` counts the instance's frames on its page from 1, so a
  later frame of one key replaces an earlier one. The live module reads the same layout
  from an `ArrayBuffer` (spec/05 §9.4).
  """

  @typedoc "A frame read back: what its header names and its bytes."
  @type t :: %{
          instance: String.t(),
          token: String.t(),
          key: String.t(),
          seq: non_neg_integer(),
          bytes: binary()
        }

  @max_name 255
  @max_u32 0xFFFFFFFF

  @doc """
  The frame of one segment as iodata, its header first and the segment's bytes after it
  unchanged (spec/05 §9.2): `{:ok, iodata}`, or `{:error, faults}`: `{[field], {:type,
  :string}}` for an instance, token or key that is no non-empty string,
  `{[field], {:too_long, 255}}` for one over 255 bytes, `{[:seq], {:type, :u32}}` for a
  sequence that is no integer from 0 to 4,294,967,295 and `{[:bytes], {:type, :iodata}}`
  for bytes that are no iodata or longer than that.

      iex> {:ok, frame} = Macaw.Live.Stream.Frame.encode("s-grid", "7", "c0", 1, <<1, 2, 3>>)
      iex> IO.iodata_to_binary(frame)
      <<6, "s-grid", 1, "7", 2, "c0", 0, 0, 0, 1, 0, 0, 0, 3, 1, 2, 3>>
  """
  @spec encode(String.t(), String.t(), String.t(), non_neg_integer(), iodata()) ::
          {:ok, iodata()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def encode(instance, token, key, seq, bytes) do
    faults =
      name(instance, :instance) ++
        name(token, :token) ++ name(key, :key) ++ seq(seq) ++ size_faults(bytes)

    case faults do
      [] ->
        {:ok, length} = size(bytes)

        header =
          <<byte_size(instance), instance::binary, byte_size(token), token::binary,
            byte_size(key), key::binary, seq::32, length::32>>

        {:ok, [header | bytes]}

      faults ->
        {:error, faults}
    end
  end

  @doc """
  A frame read back from its bytes (spec/05 §9.2), as the live module reads it: `{:ok,
  frame}`, or `{:error, [{[], reason}]}`, `reason` `{:type, :binary}` for anything but a
  binary, `:truncated` for a header or bytes shorter than it says and `:trailing` for
  bytes past its length.

      iex> Macaw.Live.Stream.Frame.decode(<<1, "i", 1, "t", 1, "k", 0, 0, 0, 2, 0, 0, 0, 1, 9>>)
      {:ok, %{instance: "i", token: "t", key: "k", seq: 2, bytes: <<9>>}}
  """
  @spec decode(term()) :: {:ok, t()} | {:error, [Macaw.Layers.Fault.t(), ...]}
  def decode(frame) when is_binary(frame) do
    with <<ilen, instance::binary-size(ilen), tlen, token::binary-size(tlen), klen,
           key::binary-size(klen), seq::32, length::32, rest::binary>> <- frame,
         <<bytes::binary-size(^length), trailing::binary>> <- rest do
      if trailing == "",
        do: {:ok, %{instance: instance, token: token, key: key, seq: seq, bytes: bytes}},
        else: {:error, [{[], :trailing}]}
    else
      _short -> {:error, [{[], :truncated}]}
    end
  end

  def decode(_other), do: {:error, [{[], {:type, :binary}}]}

  @doc false
  # Whether `value` names an instance, a token or a key in a header: `[]`, or its fault.
  @spec name(term(), atom()) :: [Macaw.Layers.Fault.t()]
  def name(value, field) when is_binary(value) and value != "" do
    if byte_size(value) <= @max_name, do: [], else: [{[field], {:too_long, @max_name}}]
  end

  def name(_value, field), do: [{[field], {:type, :string}}]

  defp seq(n) when is_integer(n) and n >= 0 and n <= @max_u32, do: []
  defp seq(_n), do: [{[:seq], {:type, :u32}}]

  defp size_faults(bytes) do
    case size(bytes) do
      {:ok, n} when n <= @max_u32 -> []
      _other -> [{[:bytes], {:type, :iodata}}]
    end
  end

  @doc false
  # The bytes iodata holds, walked without raising: `{:ok, bytes}`, or `:error` for a term
  # that is no iodata. A binary costs one step, a list one step an element.
  @spec size(term()) :: {:ok, non_neg_integer()} | :error
  def size(bytes) when is_binary(bytes), do: {:ok, byte_size(bytes)}
  def size(bytes) when is_list(bytes), do: list_size(bytes, 0)
  def size(_other), do: :error

  defp list_size([], n), do: {:ok, n}
  defp list_size(tail, n) when is_binary(tail), do: {:ok, n + byte_size(tail)}

  defp list_size([byte | rest], n) when is_integer(byte) and byte >= 0 and byte <= 255,
    do: list_size(rest, n + 1)

  defp list_size([part | rest], n) when is_binary(part) or is_list(part) do
    case size(part) do
      {:ok, m} -> list_size(rest, n + m)
      :error -> :error
    end
  end

  defp list_size(_other, _n), do: :error
end

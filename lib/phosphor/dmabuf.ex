defmodule Phosphor.DmaBuf do
  @moduledoc """
  GC-managed handle to an exported Linux DMA-BUF (`PRIME`) file descriptor.

  Wraps the underlying OS file descriptor in a NIF resource whose destructor
  closes the descriptor automatically on garbage collection, while also
  supporting deterministic, idempotent `close/1`.
  """

  alias Phosphor.NIF

  @enforce_keys [:ref, :fd, :size]
  defstruct [:ref, :fd, :size]

  @type t :: %__MODULE__{
          ref: reference(),
          fd: non_neg_integer(),
          size: non_neg_integer()
        }

  @doc """
  Returns the currently open numeric OS file descriptor, or `{:error, :closed}`
  if this DMA-BUF handle has already been closed.
  """
  @spec fd(t()) :: {:ok, non_neg_integer()} | {:error, :closed}
  def fd(%__MODULE__{ref: ref}), do: NIF.dmabuf_fd(ref)

  @doc """
  Closes the underlying DMA-BUF file descriptor explicitly. Safe to call multiple times.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{ref: ref}), do: NIF.dmabuf_close(ref)

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(%Phosphor.DmaBuf{fd: fd, size: size}, _opts) do
      concat(["#Phosphor.DmaBuf<fd=", to_string(fd), ", size=", to_string(size), ">"])
    end
  end
end

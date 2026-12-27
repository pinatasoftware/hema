defmodule Hema.Native do
  @moduledoc """
  BEAM NIF module backed directly by the pure-Blood `hema_native` shared library.

  Stubs fail explicitly with `:erlang.nif_error(:nif_not_loaded)` if the shared
  library is not loaded. No Elixir fallback implementations exist.
  """

  use Hema,
    otp_app: :hema,
    package: :hema_native,
    path: "native/hema_native",
    mode: :release

  @doc """
  Returns the received BEAM term unchanged without retaining `env` or `argv`.
  """
  def identity(_term), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Adds two signed 64-bit integers in Blood with explicit overflow checks.

  Raises `ArgumentError` (`:badarg`) on non-integer inputs, operands outside signed
  64-bit integer range, or signed 64-bit overflow.
  """
  def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
end

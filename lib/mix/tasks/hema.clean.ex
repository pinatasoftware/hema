defmodule Mix.Tasks.Hema.Clean do
  @shortdoc "Removes compiled Hema Blood NIF libraries and incremental build fingerprints"
  @moduledoc """
  Removes compiled shared libraries in `priv/native/` and incremental build
  fingerprints in `_build/<env>/hema/`.
  """

  use Mix.Task

  @impl true
  def run(_args) do
    Hema.Compiler.clean_all()
    Mix.shell().info("Cleaned Hema Blood NIF artifacts and fingerprints.")
  end
end

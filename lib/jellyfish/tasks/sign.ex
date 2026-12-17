defmodule Mix.Tasks.Jellyfish.Sign do
  @moduledoc """
  Signs an override, so Jellyfish can verify it before using it.

      mix jellyfish.sign rel/appup_overrides/finch/0.24.0_to_0.25.0.appup --key path/to/private.key

  Writes the signature beside the override, as `<override>.appup.sig`,
  base64-encoded. The `--key` file holds a base64-encoded Ed25519 private
  key - the same shape `mix jellyfish.gen.key` prints.

  Run this again, over the same override, whenever its contents change: a
  signature is for the exact bytes it was made from, and a stale one fails
  to verify rather than silently covering for a file it no longer matches.
  """
  use Mix.Task

  @shortdoc "Signs an override appup"

  @impl true
  def run(args) do
    {opts, args} = OptionParser.parse!(args, strict: [key: :string])

    path =
      case args do
        [path] ->
          path

        _no_single_path ->
          Mix.raise("usage: mix jellyfish.sign <path/to/override.appup> --key <path/to/key>")
      end

    key_path = opts[:key] || Mix.raise("--key is required")

    private_key =
      key_path
      |> File.read!()
      |> String.trim()
      |> Base.decode64!()

    contents = File.read!(path)
    signature = :crypto.sign(:eddsa, :none, contents, [private_key, :ed25519])
    sig_path = path <> ".sig"

    File.write!(sig_path, Base.encode64(signature))
    Mix.shell().info("wrote #{sig_path}")
  end
end

defmodule Mix.Tasks.Jellyfish.Gen.Key do
  @moduledoc """
  Generates an Ed25519 keypair for signing overrides.

      mix jellyfish.gen.key

  Prints both halves as base64, to stdout. Nothing is written to disk -
  redirect what you need:

      mix jellyfish.gen.key > keys.txt

  The private key signs overrides, with `mix jellyfish.sign`. Keep it secret -
  anyone holding it can produce a signature Jellyfish will trust. The public
  key is what goes into the config of every project that should trust it:

      config :jellyfish, trusted_signing_keys: [Base.decode64!("...")]
  """
  use Mix.Task

  @shortdoc "Generates an Ed25519 signing keypair"

  @impl true
  def run(_args) do
    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)

    Mix.shell().info("""
    private key (keep secret - used by mix jellyfish.sign):
    #{Base.encode64(private_key)}

    public key (goes into :trusted_signing_keys):
    #{Base.encode64(public_key)}
    """)
  end
end

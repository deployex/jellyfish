defmodule Mix.Tasks.Jellyfish.Gen.KeyTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Jellyfish.Gen.Key

  test "prints a private and a public key, each valid base64 for an Ed25519 key" do
    output = ExUnit.CaptureIO.capture_io(fn -> Key.run([]) end)

    assert [_, private_b64] = Regex.run(~r/private key.*?:\n(\S+)/s, output)
    assert [_, public_b64] = Regex.run(~r/public key.*?:\n(\S+)/s, output)

    assert {:ok, private_key} = Base.decode64(private_b64)
    assert {:ok, public_key} = Base.decode64(public_b64)

    # An Ed25519 private key, as :crypto.generate_key hands it back, and its
    # matching public key, are both 32 bytes.
    assert byte_size(private_key) == 32
    assert byte_size(public_key) == 32

    # And they actually work together: a signature made with the private
    # key verifies against the public one.
    signature = :crypto.sign(:eddsa, :none, "sample", [private_key, :ed25519])
    assert :crypto.verify(:eddsa, :none, "sample", signature, [public_key, :ed25519])
  end

  test "generates a different keypair on each run" do
    output1 = ExUnit.CaptureIO.capture_io(fn -> Key.run([]) end)
    output2 = ExUnit.CaptureIO.capture_io(fn -> Key.run([]) end)

    refute output1 == output2
  end
end

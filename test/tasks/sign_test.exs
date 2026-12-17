defmodule Mix.Tasks.Jellyfish.SignTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Jellyfish.Sign

  @tmp_dir Path.join(System.tmp_dir!(), "jellyfish_sign_test")

  setup do
    File.rm_rf!(@tmp_dir)
    File.mkdir_p!(@tmp_dir)
    on_exit(fn -> File.rm_rf!(@tmp_dir) end)

    {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
    key_path = Path.join(@tmp_dir, "private.key")
    File.write!(key_path, Base.encode64(private_key))

    override_path = Path.join(@tmp_dir, "0.1.0_to_0.2.0.appup")
    File.write!(override_path, ~s|{"0.2.0", [{"0.1.0", []}], [{"0.1.0", []}]}.\n|)

    %{key_path: key_path, override_path: override_path, public_key: public_key}
  end

  test "writes a signature that verifies against the matching public key", ctx do
    output =
      ExUnit.CaptureIO.capture_io(fn ->
        assert :ok = Sign.run([ctx.override_path, "--key", ctx.key_path])
      end)

    assert output =~ "wrote #{ctx.override_path}.sig"

    signature = (ctx.override_path <> ".sig") |> File.read!() |> Base.decode64!()
    contents = File.read!(ctx.override_path)

    assert :crypto.verify(:eddsa, :none, contents, signature, [ctx.public_key, :ed25519])
  end

  test "the signature does not verify against a different key", ctx do
    ExUnit.CaptureIO.capture_io(fn ->
      Sign.run([ctx.override_path, "--key", ctx.key_path])
    end)

    {other_public_key, _other_private} = :crypto.generate_key(:eddsa, :ed25519)
    signature = (ctx.override_path <> ".sig") |> File.read!() |> Base.decode64!()
    contents = File.read!(ctx.override_path)

    refute :crypto.verify(:eddsa, :none, contents, signature, [other_public_key, :ed25519])
  end

  test "raises when --key is missing", ctx do
    assert_raise Mix.Error, ~r/--key is required/, fn ->
      ExUnit.CaptureIO.capture_io(fn -> Sign.run([ctx.override_path]) end)
    end
  end

  test "raises when no override path is given" do
    assert_raise Mix.Error, ~r/usage: mix jellyfish\.sign/, fn ->
      ExUnit.CaptureIO.capture_io(fn -> Sign.run(["--key", "whatever"]) end)
    end
  end
end

defmodule Mix.Tasks.Compile.GenAppupTest.FixtureProject do
  @moduledoc false

  # Reuses the real project config but swaps in a fake production
  # dependency, so GenAppup's dependency-generation loop (normally
  # empty, since this project has no runtime deps of its own) can be
  # exercised.
  def project, do: Jellyfish.MixProject.project() |> Keyword.put(:deps, [{:fakeapp, ">= 0.0.0"}])
end

defmodule Mix.Tasks.Compile.GenAppupTest.TransitiveFixtureProject do
  @moduledoc false

  # Declares one of this project's own dependencies as a production
  # dependency. mix_audit brings in jason and yaml_elixir, and yaml_elixir
  # brings in yamerl, none of which the fixture declares.
  def project do
    Jellyfish.MixProject.project() |> Keyword.put(:deps, [{:mix_audit, "~> 2.1"}])
  end
end

defmodule Mix.Tasks.Compile.GenAppupTest.RecipeProviderStub do
  @moduledoc false

  # Reads what to do from application env, set per-test, so one stub module
  # can play every recipe provider in the describe block below.
  @behaviour Jellyfish.Releases.RecipeProvider

  @impl true
  def fetch(app, v1, v2) do
    case Application.fetch_env(:jellyfish, :test_recipe_provider_result) do
      {:ok, fun} -> fun.(app, v1, v2)
      :error -> :not_found
    end
  end
end

defmodule Mix.Tasks.Compile.GenAppupTest do
  use ExUnit.Case, async: false

  alias Jellyfish.Releases.Override
  alias Mix.Tasks.Compile.GenAppup

  @app_name Mix.Project.config()[:app]
  @output_dir "_build/#{Mix.env()}/rel/#{@app_name}"

  setup do
    File.rm_rf!(@output_dir)

    on_exit(fn ->
      File.rm_rf!("rel")
      File.rm_rf!(@output_dir)
    end)

    :ok
  end

  # Seeds a fake previous release under @output_dir/lib/<app>-<version>/ebin
  # by copying the currently compiled app and rewriting its declared
  # version, giving Appup.make a real (if diff-free) pair of .app/.beam
  # trees to compare against.
  defp seed_previous_release(version) do
    current_ebin = Path.join(Application.app_dir(@app_name), "ebin")
    previous_ebin = Path.join([@output_dir, "lib", "#{@app_name}-#{version}", "ebin"])
    File.mkdir_p!(previous_ebin)

    for entry <- File.ls!(current_ebin) do
      File.cp!(Path.join(current_ebin, entry), Path.join(previous_ebin, entry))
    end

    {:ok, [{:application, app, meta}]} =
      Path.join(previous_ebin, "#{@app_name}.app") |> :file.consult()

    previous_meta = Keyword.put(meta, :vsn, String.to_charlist(version))

    :ok =
      :file.write_file(
        Path.join(previous_ebin, "#{@app_name}.app") |> String.to_charlist(),
        :io_lib.fwrite(~c"~p.\n", [{:application, app, previous_meta}])
      )
  end

  @tag :capture_log
  test "returns :ok and skips appup generation when no previous release version exists" do
    # No release has been assembled under _build/test/rel/<app>, so there is
    # nothing to diff against and generation should be a no-op, not a crash.
    assert :ok = GenAppup.run(release_name: @app_name)
  end

  @tag :capture_log
  test "generates an appup when a previous release version is found" do
    version = Mix.Project.config()[:version]
    previous_version = "0.0.1"
    seed_previous_release(previous_version)

    assert :ok = GenAppup.run(release_name: @app_name)

    appup_dir = Path.join(["rel", "appups", "#{@app_name}"])
    assert File.exists?(Path.join(appup_dir, "#{previous_version}_to_#{version}.appup"))
    assert File.exists?(Path.join(appup_dir, "jellyfish.json"))

    jellyfish_json =
      appup_dir |> Path.join("jellyfish.json") |> File.read!() |> Jason.decode!()

    app_name_str = to_string(@app_name)

    assert %{
             "name" => ^app_name_str,
             "type" => "project",
             "from" => ^previous_version,
             "to" => ^version,
             "format_version" => 2,
             "generator" => generator,
             "generation_method" => "static",
             "override_file" => nil,
             "appup_signed" => false
           } = jellyfish_json

    assert generator =~ ~r|^jellyfish/\d+\.\d+\.\d+|
  end

  describe "with an override" do
    setup do
      version = Mix.Project.config()[:version]
      seed_previous_release("0.0.1")

      %{version: version, generated: "rel/appups/#{@app_name}/0.0.1_to_#{version}.appup"}
    end

    defp write_override!(app, name, contents) do
      path = Path.join(["rel", "appup_overrides", "#{app}", name])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
      path
    end

    test "uses the appup written by hand for this upgrade, as it is", ctx do
      override = """
      %% The generated instructions do not work for this upgrade, these stop and start it.
      {"#{ctx.version}",
       [{"0.0.1", [{stop, ['Elixir.Jellyfish']}, {start, ['Elixir.Jellyfish']}]}],
       [{"0.0.1", []}]}.
      """

      path = write_override!(@app_name, "0.0.1_to_#{ctx.version}.appup", override)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          assert :ok = GenAppup.run(release_name: @app_name)
        end)

      assert output =~ "from the override #{path}"

      # With its comments, which say why it was written
      assert File.read!(ctx.generated) == override

      assert %{
               "from" => "0.0.1",
               "to" => to,
               "generation_method" => "override",
               "override_file" => override_file,
               "appup_signed" => false
             } = "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()

      assert to == ctx.version
      assert override_file == Path.expand(path)
    end

    @tag :capture_log
    test "ignores the override of another upgrade", ctx do
      write_override!(@app_name, "0.0.1_to_9.9.9.appup", """
      {"9.9.9", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """)

      write_override!(:another_app, "0.0.1_to_#{ctx.version}.appup", """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """)

      assert :ok = GenAppup.run(release_name: @app_name)

      # The previous release is a copy of the current one, so nothing changed
      assert {:ok, [{_to, [{~c"0.0.1", []}], [{~c"0.0.1", []}]}]} =
               :file.consult(String.to_charlist(ctx.generated))
    end

    @tag :capture_log
    test "fails the build when the override is not an appup for the versions of its name",
         ctx do
      for contents <- [
            ~s|{"9.9.9", [{"0.0.1", []}], [{"0.0.1", []}]}.\n|,
            ~s|{"#{ctx.version}", [{"0.0.2", []}], [{"0.0.2", []}]}.\n|,
            "not_an_appup.\n",
            "{unterminated"
          ] do
        write_override!(@app_name, "0.0.1_to_#{ctx.version}.appup", contents)

        assert {:error, [%Mix.Task.Compiler.Diagnostic{severity: :error, message: message}]} =
                 GenAppup.run(release_name: @app_name)

        assert message =~ "invalid_override"
        refute File.exists?(ctx.generated)
      end
    end

    @tag :capture_log
    test "says which versions the override has when they are not the expected ones", ctx do
      # No downgrade, which the relup of a hot upgrade is also built with
      write_override!(
        @app_name,
        "0.0.1_to_#{ctx.version}.appup",
        ~s|{"#{ctx.version}", [{"0.0.1", []}], []}.\n|
      )

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      version = inspect(ctx.version)

      assert message =~
               ~s|expected: [to: #{version}, upgrade_from: ["0.0.1"], downgrade_to: ["0.0.1"]]|

      assert message =~ ~s|got: [to: #{version}, upgrade_from: ["0.0.1"], downgrade_to: []]|
    end
  end

  describe "with a signed override" do
    setup do
      version = Mix.Project.config()[:version]
      seed_previous_release("0.0.1")

      {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      Application.put_env(:jellyfish, :trusted_signing_keys, [public_key])

      on_exit(fn ->
        Application.delete_env(:jellyfish, :trusted_signing_keys)
        Application.delete_env(:jellyfish, :require_signed_overrides)
      end)

      %{
        version: version,
        generated: "rel/appups/#{@app_name}/0.0.1_to_#{version}.appup",
        private_key: private_key
      }
    end

    defp write_signed_override!(app, name, contents, private_key) do
      path = write_override!(app, name, contents)
      signature = :crypto.sign(:eddsa, :none, contents, [private_key, :ed25519])
      File.write!(path <> ".sig", Base.encode64(signature))
      path
    end

    test "uses an override whose signature verifies", ctx do
      override = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      write_signed_override!(
        @app_name,
        "0.0.1_to_#{ctx.version}.appup",
        override,
        ctx.private_key
      )

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"appup_signed" => true} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    @tag :capture_log
    test "fails the build when the signature does not verify against any trusted key", ctx do
      override = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      path = write_override!(@app_name, "0.0.1_to_#{ctx.version}.appup", override)
      # Signed with a key nobody trusts
      {_other_public, other_private} = :crypto.generate_key(:eddsa, :ed25519)
      signature = :crypto.sign(:eddsa, :none, override, [other_private, :ed25519])
      File.write!(path <> ".sig", Base.encode64(signature))

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "signature_verification_failed"
      refute File.exists?(ctx.generated)
    end

    @tag :capture_log
    test "fails the build when an override has no signature and one is required", ctx do
      Application.put_env(:jellyfish, :require_signed_overrides, true)

      write_override!(@app_name, "0.0.1_to_#{ctx.version}.appup", """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """)

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "missing_required_signature"
      refute File.exists?(ctx.generated)
    end

    test "an unsigned override still works when signing is not required", ctx do
      write_override!(@app_name, "0.0.1_to_#{ctx.version}.appup", """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"appup_signed" => false} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end
  end

  describe "with a recipe provider" do
    setup do
      version = Mix.Project.config()[:version]
      seed_previous_release("0.0.1")

      Application.put_env(
        :jellyfish,
        :recipe_provider,
        Mix.Tasks.Compile.GenAppupTest.RecipeProviderStub
      )

      on_exit(fn ->
        Application.delete_env(:jellyfish, :recipe_provider)
        Application.delete_env(:jellyfish, :test_recipe_provider_result)
        Application.delete_env(:jellyfish, :trusted_signing_keys)
      end)

      %{version: version, generated: "rel/appups/#{@app_name}/0.0.1_to_#{version}.appup"}
    end

    defp stub_recipe_provider(fun),
      do: Application.put_env(:jellyfish, :test_recipe_provider_result, fun)

    test "uses the appup a provider fetches, as an override", ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      stub_recipe_provider(fn app, v1, v2 ->
        path = Override.local_path(app, v1, v2)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, recipe)
        :ok
      end)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert File.read!(ctx.generated) == recipe

      assert %{"generation_method" => "override", "appup_signed" => false} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    test "falls back to generating an appup when the provider has nothing for this jump" do
      stub_recipe_provider(fn _app, _v1, _v2 -> :not_found end)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"generation_method" => "static"} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    @tag :capture_log
    test "fails the build when the provider errors instead of falling back", ctx do
      stub_recipe_provider(fn _app, _v1, _v2 -> {:error, :network_down} end)

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "network_down"
      refute File.exists?(ctx.generated)
    end

    test "verifies a signature the provider wrote alongside the recipe", ctx do
      {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      Application.put_env(:jellyfish, :trusted_signing_keys, [public_key])

      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      stub_recipe_provider(fn app, v1, v2 ->
        path = Override.local_path(app, v1, v2)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, recipe)
        signature = :crypto.sign(:eddsa, :none, recipe, [private_key, :ed25519])
        File.write!(path <> ".sig", Base.encode64(signature))
        :ok
      end)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"appup_signed" => true} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    @tag :capture_log
    test "fails the build when the provider's signature does not verify", ctx do
      {_public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      # Nobody trusts this key
      Application.put_env(:jellyfish, :trusted_signing_keys, [])

      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      stub_recipe_provider(fn app, v1, v2 ->
        path = Override.local_path(app, v1, v2)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, recipe)
        signature = :crypto.sign(:eddsa, :none, recipe, [private_key, :ed25519])
        File.write!(path <> ".sig", Base.encode64(signature))
        :ok
      end)

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "signature_verification_failed"
      refute File.exists?(ctx.generated)
    end
  end

  describe "a recipe provider shipped by an optional dependency" do
    # Models deployex_pro: a module that is not part of this project at all, compiled on
    # its own and placed on the code path exactly as `mix deps.get` would lay out a real
    # dependency's ebin - not a module defined inside this test file, the way
    # RecipeProviderStub is above. A free user who never adds the dependency has nothing
    # on the code path for Jellyfish to find, which is the point: :recipe_provider stays
    # unset, fetch_recipe/3 never looks for the module, and the build is unaffected - every
    # other describe block in this file already runs with no provider configured and no
    # such dependency present, which is exactly that case.
    @fake_dep_root Path.join(System.tmp_dir!(), "jellyfish_gen_appup_test_deployex_pro")

    setup do
      version = Mix.Project.config()[:version]
      seed_previous_release("0.0.1")

      ebin = Path.join(@fake_dep_root, "deployex_pro-1.0.0/ebin")
      File.rm_rf!(@fake_dep_root)
      File.mkdir_p!(ebin)

      source_path = Path.join(@fake_dep_root, "recipe_provider.ex")

      File.write!(source_path, """
      defmodule DeployexPro.RecipeProvider do
        @moduledoc false
        @behaviour Jellyfish.Releases.RecipeProvider

        @impl true
        def fetch(app, v1, v2) do
          case Application.fetch_env(:jellyfish, :test_recipe_provider_result) do
            {:ok, fun} -> fun.(app, v1, v2)
            :error -> :not_found
          end
        end
      end
      """)

      [{module, bytecode}] = Code.compile_file(source_path)
      File.write!(Path.join(ebin, "Elixir.DeployexPro.RecipeProvider.beam"), bytecode)

      # Compiling just now also loaded it into this VM - unload it, so the only copy left
      # is the one on disk, loaded from the dependency's own ebin like a real one would be.
      :code.purge(module)
      :code.delete(module)

      ebin_path = String.to_charlist(ebin)
      :code.add_patha(ebin_path)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
        :code.del_path(ebin_path)
        File.rm_rf!(@fake_dep_root)
        Application.delete_env(:jellyfish, :recipe_provider)
        Application.delete_env(:jellyfish, :test_recipe_provider_result)
      end)

      %{
        version: version,
        generated: "rel/appups/#{@app_name}/0.0.1_to_#{version}.appup",
        module: module
      }
    end

    test "is called when configured, loaded fresh from the dependency's own ebin", ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      Application.put_env(:jellyfish, :test_recipe_provider_result, fn app, v1, v2 ->
        path = Override.local_path(app, v1, v2)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, recipe)
        :ok
      end)

      Application.put_env(:jellyfish, :recipe_provider, ctx.module)

      assert :ok = GenAppup.run(release_name: @app_name)
      assert File.read!(ctx.generated) == recipe

      assert %{"generation_method" => "override", "override_file" => override_file} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()

      assert override_file == Override.local_path(@app_name, "0.0.1", ctx.version)
    end

    test "a build that never configures it never calls the dependency at all", ctx do
      # The dependency is on the code path (as it would be for a paying customer's
      # build that just hasn't turned Pro features on), but :recipe_provider is unset -
      # the same free-tier state as every other test in this file.
      refute Application.get_env(:jellyfish, :recipe_provider)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"generation_method" => "static"} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()

      loaded_modules = Enum.map(:code.all_loaded(), &elem(&1, 0))
      refute ctx.module in loaded_modules
    end

    @tag :capture_log
    test "an override it fetches still needs :trusted_signing_keys, since this provider has no signing_keys/0",
         ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      {_public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)
      signature = :crypto.sign(:eddsa, :none, recipe, [private_key, :ed25519])

      Application.put_env(:jellyfish, :test_recipe_provider_result, fn app, v1, v2 ->
        path = Override.local_path(app, v1, v2)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, recipe)
        File.write!(path <> ".sig", Base.encode64(signature))
        :ok
      end)

      Application.put_env(:jellyfish, :recipe_provider, ctx.module)

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "signature_verification_failed"
    end
  end

  describe "a recipe provider that also supplies signing keys" do
    # Same technique as above, but this fake dependency implements the optional
    # signing_keys/0 callback too, so Jellyfish can trust a recipe it fetches without
    # the customer having to configure :trusted_signing_keys by hand at all.
    @fake_dep_root Path.join(
                     System.tmp_dir!(),
                     "jellyfish_gen_appup_test_deployex_pro_signing"
                   )

    setup do
      version = Mix.Project.config()[:version]
      seed_previous_release("0.0.1")

      {public_key, private_key} = :crypto.generate_key(:eddsa, :ed25519)

      ebin = Path.join(@fake_dep_root, "deployex_pro-1.0.0/ebin")
      File.rm_rf!(@fake_dep_root)
      File.mkdir_p!(ebin)

      source_path = Path.join(@fake_dep_root, "signing_recipe_provider.ex")

      File.write!(source_path, """
      defmodule DeployexPro.SigningRecipeProvider do
        @moduledoc false
        @behaviour Jellyfish.Releases.RecipeProvider

        @impl true
        def fetch(app, v1, v2) do
          case Application.fetch_env(:jellyfish, :test_recipe_provider_result) do
            {:ok, fun} -> fun.(app, v1, v2)
            :error -> :not_found
          end
        end

        @impl true
        def signing_keys, do: [Base.decode64!("#{Base.encode64(public_key)}")]
      end
      """)

      [{module, bytecode}] = Code.compile_file(source_path)
      File.write!(Path.join(ebin, "Elixir.DeployexPro.SigningRecipeProvider.beam"), bytecode)

      :code.purge(module)
      :code.delete(module)

      ebin_path = String.to_charlist(ebin)
      :code.add_patha(ebin_path)

      Application.put_env(:jellyfish, :recipe_provider, module)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
        :code.del_path(ebin_path)
        File.rm_rf!(@fake_dep_root)
        Application.delete_env(:jellyfish, :recipe_provider)
        Application.delete_env(:jellyfish, :test_recipe_provider_result)
        Application.delete_env(:jellyfish, :trusted_signing_keys)
      end)

      %{
        version: version,
        generated: "rel/appups/#{@app_name}/0.0.1_to_#{version}.appup",
        private_key: private_key
      }
    end

    defp write_fetched_recipe!(path, recipe, private_key) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, recipe)
      signature = :crypto.sign(:eddsa, :none, recipe, [private_key, :ed25519])
      File.write!(path <> ".sig", Base.encode64(signature))
    end

    test "trusts a signature made with the provider's key, with no :trusted_signing_keys configured",
         ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      Application.put_env(:jellyfish, :test_recipe_provider_result, fn app, v1, v2 ->
        write_fetched_recipe!(Override.local_path(app, v1, v2), recipe, ctx.private_key)
        :ok
      end)

      refute Application.get_env(:jellyfish, :trusted_signing_keys)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"appup_signed" => true} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    test "trusts it alongside a separately configured :trusted_signing_keys entry", ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      {other_public_key, _other_private} = :crypto.generate_key(:eddsa, :ed25519)
      Application.put_env(:jellyfish, :trusted_signing_keys, [other_public_key])

      Application.put_env(:jellyfish, :test_recipe_provider_result, fn app, v1, v2 ->
        write_fetched_recipe!(Override.local_path(app, v1, v2), recipe, ctx.private_key)
        :ok
      end)

      assert :ok = GenAppup.run(release_name: @app_name)

      assert %{"appup_signed" => true} =
               "rel/appups/#{@app_name}/jellyfish.json" |> File.read!() |> Jason.decode!()
    end

    @tag :capture_log
    test "still fails a signature made with a key the provider does not vouch for", ctx do
      recipe = """
      {"#{ctx.version}", [{"0.0.1", [{stop, ['Elixir.Jellyfish']}]}], [{"0.0.1", []}]}.
      """

      {_other_public, other_private} = :crypto.generate_key(:eddsa, :ed25519)

      Application.put_env(:jellyfish, :test_recipe_provider_result, fn app, v1, v2 ->
        write_fetched_recipe!(Override.local_path(app, v1, v2), recipe, other_private)
        :ok
      end)

      assert {:error, [%Mix.Task.Compiler.Diagnostic{message: message}]} =
               GenAppup.run(release_name: @app_name)

      assert message =~ "signature_verification_failed"
      refute File.exists?(ctx.generated)
    end
  end

  describe "appups left by an earlier build" do
    setup do
      version = Mix.Project.config()[:version]
      appup_dir = Path.join(["rel", "appups", "#{@app_name}"])
      File.mkdir_p!(appup_dir)

      {:ok, version: version, appup_dir: appup_dir}
    end

    @tag :capture_log
    test "removes the one for the current version when this build upgrades from nothing", ctx do
      stale = Path.join(ctx.appup_dir, "0.0.1_to_#{ctx.version}.appup")
      File.write!(stale, "stale")
      File.write!(Path.join(ctx.appup_dir, "jellyfish.json"), "{}")

      assert :ok = GenAppup.run(release_name: @app_name)

      refute File.exists?(stale)
      refute File.exists?(Path.join(ctx.appup_dir, "jellyfish.json"))
    end

    @tag :capture_log
    test "keeps the ones for other versions", ctx do
      other = Path.join(ctx.appup_dir, "0.0.1_to_0.0.2.appup")
      File.write!(other, "other")
      File.write!(Path.join(ctx.appup_dir, "jellyfish.json"), "{}")

      assert :ok = GenAppup.run(release_name: @app_name)

      assert File.exists?(other)
      assert File.exists?(Path.join(ctx.appup_dir, "jellyfish.json"))
    end

    @tag :capture_log
    test "removes the one from another version when this build writes its own", ctx do
      stale = Path.join(ctx.appup_dir, "0.0.1_to_#{ctx.version}.appup")
      File.write!(stale, "stale")
      seed_previous_release("0.0.2")

      assert :ok = GenAppup.run(release_name: @app_name)

      refute File.exists?(stale)
      assert File.exists?(Path.join(ctx.appup_dir, "0.0.2_to_#{ctx.version}.appup"))

      assert %{"from" => "0.0.2"} =
               ctx.appup_dir |> Path.join("jellyfish.json") |> File.read!() |> Jason.decode!()
    end
  end

  @tag :capture_log
  test "when multiple previous releases exist, upgrades from the highest version" do
    version = Mix.Project.config()[:version]
    seed_previous_release("0.0.1")
    seed_previous_release("0.0.2")

    assert :ok = GenAppup.run(release_name: @app_name)

    appup_dir = Path.join(["rel", "appups", "#{@app_name}"])
    assert File.exists?(Path.join(appup_dir, "0.0.2_to_#{version}.appup"))
    refute File.exists?(Path.join(appup_dir, "0.0.1_to_#{version}.appup"))
  end

  @tag :capture_log
  test "also generates a no-op appup for a declared production dependency that is not yet loaded" do
    fake_app_root = Path.join(System.tmp_dir!(), "jellyfish_gen_appup_test_fakeapp")
    fake_app_ebin = Path.join(fake_app_root, "fakeapp-0.1.0/ebin")
    File.rm_rf!(fake_app_root)
    File.mkdir_p!(fake_app_ebin)

    File.write!(
      Path.join(fake_app_ebin, "fakeapp.app"),
      "{application, fakeapp, [{vsn, \"0.1.0\"}, {applications, []}, {description, \"\"}, {modules, []}]}."
    )

    Application.unload(:fakeapp)
    fake_app_ebin_path = String.to_charlist(fake_app_ebin)
    :code.add_patha(fake_app_ebin_path)

    on_exit(fn ->
      :code.del_path(fake_app_ebin_path)
      Application.unload(:fakeapp)
      File.rm_rf!(fake_app_root)
    end)

    Mix.Project.push(Mix.Tasks.Compile.GenAppupTest.FixtureProject)
    on_exit(fn -> Mix.Project.pop() end)

    assert :ok = GenAppup.run(release_name: @app_name)
  end

  describe "the version a dependency is upgraded from" do
    setup do
      # The dependency as this build has it, 0.1.0
      fake_app_root = Path.join(System.tmp_dir!(), "jellyfish_gen_appup_test_previous")
      fake_app_ebin = Path.join(fake_app_root, "fakeapp-0.1.0/ebin")
      File.rm_rf!(fake_app_root)
      File.mkdir_p!(fake_app_ebin)
      File.write!(Path.join(fake_app_ebin, "fakeapp.app"), fakeapp("0.1.0"))

      Application.unload(:fakeapp)
      fake_app_ebin_path = String.to_charlist(fake_app_ebin)
      :code.add_patha(fake_app_ebin_path)

      Mix.Project.push(Mix.Tasks.Compile.GenAppupTest.FixtureProject)

      on_exit(fn ->
        Mix.Project.pop()
        :code.del_path(fake_app_ebin_path)
        Application.unload(:fakeapp)
        File.rm_rf!(fake_app_root)
      end)

      # The project was 0.0.1 in the previous release, and an older version of the
      # dependency is still in the release directory, from a release before that one
      seed_previous_release("0.0.1")
      old_ebin = Path.join([@output_dir, "lib", "fakeapp-0.0.9", "ebin"])
      File.mkdir_p!(old_ebin)
      File.write!(Path.join(old_ebin, "fakeapp.app"), fakeapp("0.0.9"))

      {:ok, appup_dir: Path.join(["rel", "appups", "fakeapp"])}
    end

    defp fakeapp(version) do
      ~s|{application, fakeapp, [{vsn, "#{version}"}, {applications, []}, | <>
        ~s|{description, ""}, {modules, []}]}.|
    end

    defp write_previous_rel!(fakeapp_version) do
      dir = Path.join([@output_dir, "releases", "0.0.1"])
      File.mkdir_p!(dir)

      File.write!(
        Path.join(dir, "#{@app_name}.rel"),
        ~s|{release,{"#{@app_name}","0.0.1"},{erts,"16.0"},| <>
          ~s|[{#{@app_name},"0.0.1"},{fakeapp,"#{fakeapp_version}"}]}.|
      )
    end

    @tag :capture_log
    test "is the one the previous release shipped, not an older one still around", ctx do
      write_previous_rel!("0.0.9")

      assert :ok = GenAppup.run(release_name: @app_name)
      assert File.exists?(Path.join(ctx.appup_dir, "0.0.9_to_0.1.0.appup"))
    end

    @tag :capture_log
    test "gets no appup when the previous release already shipped this version", ctx do
      write_previous_rel!("0.1.0")
      File.mkdir_p!(ctx.appup_dir)
      File.write!(Path.join(ctx.appup_dir, "0.0.9_to_0.1.0.appup"), "from an earlier build")

      assert :ok = GenAppup.run(release_name: @app_name)
      refute File.exists?(Path.join(ctx.appup_dir, "0.0.9_to_0.1.0.appup"))
    end

    @tag :capture_log
    test "falls back to the versions that are there when the previous release has no .rel",
         ctx do
      assert :ok = GenAppup.run(release_name: @app_name)
      assert File.exists?(Path.join(ctx.appup_dir, "0.0.9_to_0.1.0.appup"))
    end
  end

  describe "transitive dependencies" do
    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      # Mix resolves the dependencies of a nested project from the project
      # below it, so the fixture has to replace this project, not sit on top.
      %{name: name, file: file} = Mix.Project.pop()
      Mix.Project.push(Mix.Tasks.Compile.GenAppupTest.TransitiveFixtureProject, file)

      on_exit(fn ->
        Mix.Project.pop()
        Mix.Project.push(name, file)
        Mix.shell(shell)
      end)

      :ok
    end

    @tag :capture_log
    test "checks the dependencies that a declared production dependency brings in" do
      assert :ok = GenAppup.run(release_name: @app_name)

      for app <- ["mix_audit", "jason", "yaml_elixir", "yamerl"] do
        assert processed?(app), "expected #{app} to be checked for appups"
      end
    end

    @tag :capture_log
    test "skips the transitive dependencies that the release does not ship" do
      assert :ok =
               GenAppup.run(release_name: @app_name, release_apps: [:mix_audit, :yaml_elixir])

      assert processed?("mix_audit")
      assert processed?("yaml_elixir")
      refute processed?("jason")
      refute processed?("yamerl")
    end

    # Each processed app is reported on the shell as "[app] versions: ..."
    defp processed?(app) do
      {:messages, messages} = Process.info(self(), :messages)

      Enum.any?(messages, fn
        {:mix_shell, :info, [message]} -> IO.chardata_to_string(message) =~ "[#{app}]"
        _other -> false
      end)
    end
  end

  @tag :capture_log
  test "returns an error diagnostic, instead of crashing, when Appup.make reports a version mismatch" do
    current_ebin = Path.join(Application.app_dir(@app_name), "ebin")
    current_app_file = Path.join(current_ebin, "#{@app_name}.app")
    original_app_file_contents = File.read!(current_app_file)

    on_exit(fn -> File.write!(current_app_file, original_app_file_contents) end)

    previous_version = "0.0.1"
    previous_ebin = Path.join([@output_dir, "lib", "#{@app_name}-#{previous_version}", "ebin"])
    File.mkdir_p!(previous_ebin)

    for entry <- File.ls!(current_ebin) do
      File.cp!(Path.join(current_ebin, entry), Path.join(previous_ebin, entry))
    end

    {:ok, [{:application, app, meta}]} =
      Path.join(previous_ebin, "#{@app_name}.app") |> :file.consult()

    previous_meta = Keyword.put(meta, :vsn, String.to_charlist(previous_version))

    :ok =
      :file.write_file(
        Path.join(previous_ebin, "#{@app_name}.app") |> String.to_charlist(),
        :io_lib.fwrite(~c"~p.\n", [{:application, app, previous_meta}])
      )

    # Simulate the currently-loaded app's on-disk .app file drifting away
    # from what Application.spec/1 already has cached in memory - the one
    # way Appup.make's own version check can actually fail at this point.
    tampered_meta = Keyword.put(meta, :vsn, ~c"9.9.9")

    :ok =
      :file.write_file(
        String.to_charlist(current_app_file),
        :io_lib.fwrite(~c"~p.\n", [{:application, app, tampered_meta}])
      )

    assert {:error, [%Mix.Task.Compiler.Diagnostic{compiler_name: "GenAppup"}]} =
             GenAppup.run(release_name: @app_name)
  end
end

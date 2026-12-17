defmodule Mix.Tasks.Compile.GenAppup do
  @moduledoc """
  Locate previous versions and triggers the appup files generation for hot upgrades.
  Automatically generates no-op appups for apps where only config changed.
  """
  @shortdoc "Generates appup files"
  use Mix.Task.Compiler

  alias Jellyfish.Cache
  alias Jellyfish.Releases.Appup
  alias Jellyfish.Releases.Helper
  alias Jellyfish.Releases.Override

  @recursive true

  @type t :: %__MODULE__{
          app: atom() | nil,
          type: :project | :dependency,
          upgrade_from: :latest,
          output_dir: String.t() | nil
        }

  defstruct app: nil,
            type: :project,
            upgrade_from: :latest,
            output_dir: nil

  @pad_app_name 25
  @pad_versions_size 40
  @pad_current_version_size 20

  # Bump whenever the jellyfish.json field set changes in a way a reader
  # (e.g. DeployEx) would need to branch on.
  #
  # 2: added generation_method, override_file, and appup_signed, so a reader
  #    can tell how an appup was produced without parsing the shell output.
  @jellyfish_json_format_version 2

  ### ==========================================================================
  ### Callback function implementation
  ### ==========================================================================

  @impl true
  @spec run(term()) :: :ok | {:error, [Mix.Task.Compiler.Diagnostic.t(), ...]}
  def run(args) do
    # make sure loadpaths are updated
    Mix.Task.run("loadpaths", [])

    app_name = Mix.Project.config()[:app]
    build_path = Mix.Project.config()[:build_path] || "./_build"
    release_name = Keyword.get(args, :release_name, app_name)

    opts = %__MODULE__{
      app: app_name,
      output_dir: "#{build_path}/#{Mix.env()}/rel/#{release_name}/"
    }

    dependencies =
      Helper.prod_dependencies(
        Mix.Project.config()[:deps],
        Mix.Project.deps_tree(),
        Keyword.get(args, :release_apps)
      )

    with :ok <- trigger_gen_appup(app_name, opts) do
      trigger_deps_gen_appup(app_name, opts, dependencies)
    end
  end

  ### ==========================================================================
  ### Private functions
  ### ==========================================================================

  # Generate dependencies appup (only once per library)
  defp trigger_deps_gen_appup(app_name, opts, dependencies) do
    Enum.reduce_while(dependencies, :ok, fn dep_app, :ok ->
      result =
        if Cache.first_run_gen_appup?(dep_app) do
          trigger_gen_appup(app_name, %{opts | app: dep_app, type: :dependency})
        else
          :ok
        end

      case result do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp trigger_gen_appup(root_app_name, %{app: target_app} = opts) do
    padded_name = String.pad_trailing("[#{target_app}]", @pad_app_name)

    case do_gen_appup(opts) do
      {:ok, %{versions: versions, current: current, appup: false}} ->
        Cache.store_app_version(target_app, current)

        padded_versions =
          String.pad_trailing("versions: #{inspect(versions)}", @pad_versions_size)

        padded_current = String.pad_trailing("current: #{current}", @pad_current_version_size)

        Mix.shell().info([
          :cyan,
          "#{padded_name} #{padded_versions} #{padded_current} - No appups"
        ])

        :ok

      {:ok, %{versions: versions, current: current, appup: true} = result} ->
        Cache.store_app_version(target_app, current)

        padded_versions =
          String.pad_trailing("versions: #{inspect(versions)}", @pad_versions_size)

        padded_current = String.pad_trailing("current: #{current}", @pad_current_version_size)

        Mix.shell().info([
          :yellow,
          "#{padded_name} #{padded_versions} #{padded_current} - appups: #{root_app_name}/rel/appups/#{target_app}#{override_note(result)}"
        ])

        :ok

      {:error, reason} ->
        Mix.shell().info("#{padded_name} error checking appup files reason: #{inspect(reason)}")

        {:error,
         [diagnostic(:error, "Failed to generate appup for #{target_app}: #{inspect(reason)}")]}
    end
  end

  defp diagnostic(severity, message, file \\ Mix.Project.project_file()) do
    %Mix.Task.Compiler.Diagnostic{
      compiler_name: "GenAppup",
      file: file,
      position: nil,
      severity: severity,
      message: message
    }
  end

  defp do_gen_appup(%__MODULE__{
         app: app,
         output_dir: output_dir,
         type: type,
         upgrade_from: upgrade_from
       }) do
    ensure_app_loaded!(app)

    v2 = app_vsn(app)
    v2_path = Application.app_dir(app)
    all_versions = discover_versions(app, output_dir)
    previous_version = all_versions |> Map.delete(v2) |> of_previous_release(type, app)

    if map_size(previous_version) == 0 do
      # NOTE: No previous releases exist
      remove_stale_appups(app, v2, nil)
      {:ok, %{versions: Map.keys(all_versions), current: v2, appup: false}}
    else
      {v1, v1_path} = resolve_upgrade_source(upgrade_from, previous_version)
      if type == :project, do: remember_previous_release(output_dir, app, v1)
      build_appup(app, type, v1, v1_path, v2, v2_path, Map.keys(all_versions))
    end
  end

  # The release directory keeps the libraries of every release built in it, so a dependency
  # that moved once has two versions there for good. The one to upgrade from is the one the
  # previous release shipped, which is what its .rel says, and not the highest one around:
  # a dependency that has not moved since would get the same appup again in every release,
  # and one that went down and up again would be upgraded from a version no node runs.
  #
  # The previous release is the one that has the project at the version it upgrades from.
  # Without its .rel, a dependency is checked against the versions that are there, as before
  defp remember_previous_release(output_dir, app, v1) do
    applications =
      [output_dir, "releases", "*", "*.rel"]
      |> Path.join()
      |> Path.wildcard()
      |> Enum.find_value(fn rel_file ->
        with {:ok, [{:release, _name, _erts, applications}]} <- read_terms(rel_file),
             versions = Map.new(applications, &{elem(&1, 0), to_string(elem(&1, 1))}),
             ^v1 <- versions[app] do
          versions
        else
          _other -> nil
        end
      end)

    if applications && is_nil(Cache.previous_release()),
      do: Cache.store_previous_release(applications)

    :ok
  end

  defp of_previous_release(previous_version, :dependency, app) do
    case Cache.previous_release() do
      nil -> previous_version
      applications -> Map.take(previous_version, List.wrap(applications[app]))
    end
  end

  defp of_previous_release(previous_version, _type, _app), do: previous_version

  # Does app exist?
  defp ensure_app_loaded!(app) do
    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, _}} -> :ok
      {:error, _} -> System.halt(1)
    end
  end

  defp app_vsn(app) do
    app
    |> Application.spec()
    |> Keyword.get(:vsn)
    |> List.to_string()
  end

  # Look for app versions in release directory
  defp discover_versions(app, output_dir) do
    Path.join([output_dir, "lib", "#{app}-*"])
    |> Path.wildcard()
    |> Enum.map(fn appdir ->
      {:ok, [{:application, ^app, meta}]} =
        Path.join([appdir, "ebin", "#{app}.app"])
        |> read_terms()

      version =
        meta
        |> Keyword.fetch!(:vsn)
        |> List.to_string()

      {version, appdir}
    end)
    |> Map.new()
  end

  defp resolve_upgrade_source(:latest, previous_version) do
    version = previous_version |> Map.keys() |> sort_versions() |> List.first()
    {version, Map.fetch!(previous_version, version)}
  end

  defp resolve_upgrade_source(version, previous_version) do
    case Map.get(previous_version, version) do
      nil -> System.halt(1)
      path -> {version, path}
    end
  end

  # An appup written by hand for this upgrade is used as it is, see Jellyfish.Releases.Override.
  # Lacking one, a configured recipe provider gets a chance to fetch one before anything is
  # generated - see Jellyfish.Releases.RecipeProvider.
  defp build_appup(app, type, v1, v1_path, v2, v2_path, all_versions) do
    with :none <- Override.find(app, v1, v2),
         :none <- fetch_recipe(app, v1, v2),
         {:ok, appup} <- Appup.make(app, v1, v2, v1_path, v2_path) do
      write_appup_files!(app, type, v1, v2, {:generated, appup})
      {:ok, %{versions: all_versions, current: v2, appup: true}}
    else
      {:ok, override} when is_binary(override) ->
        write_appup_files!(app, type, v1, v2, {:override, override})
        {:ok, %{versions: all_versions, current: v2, appup: true, override: override}}

      {:error, _} = err ->
        err
    end
  end

  # A provider that fetches successfully is looked up again through Override.find/4, so a
  # recipe it wrote is read, validated and (when signed) verified exactly like one that was
  # already in the repository - nothing downstream needs to know the difference. A provider
  # that is not configured, or says it has nothing for this jump, falls through to generation.
  defp fetch_recipe(app, v1, v2) do
    case recipe_provider() do
      nil -> :none
      provider -> fetch_recipe(provider, app, v1, v2)
    end
  end

  defp fetch_recipe(provider, app, v1, v2) do
    if Code.ensure_loaded?(provider) and function_exported?(provider, :fetch, 3) do
      case provider.fetch(app, v1, v2) do
        :ok -> fetch_recipe_result(app, v1, v2)
        :not_found -> :none
        {:error, _} = err -> err
      end
    else
      {:error, {:recipe_provider, :not_loaded, provider}}
    end
  end

  # A provider that returns :ok is claiming it wrote the override to local_path/3; a :none
  # here means it did not, which is the exact silent-fallback the override mechanism exists
  # to prevent (see the moduledoc on Jellyfish.Releases.Override), so it is an error and not
  # a signal to fall through to generation.
  defp fetch_recipe_result(app, v1, v2) do
    case Override.find(app, v1, v2) do
      {:ok, _} = ok -> ok
      :none -> {:error, {:recipe_provider, :claimed_ok_but_missing, app}}
      {:error, _} = err -> err
    end
  end

  defp recipe_provider, do: Application.get_env(:jellyfish, :recipe_provider)

  defp override_note(%{override: override}),
    do: ", from the override #{Path.relative_to_cwd(override)}"

  defp override_note(_result), do: ""

  defp write_appup_files!(app, type, v1, v2, appup) do
    dir_path = Path.join(["rel", "appups", "#{app}"])

    {generation_method, override_file, appup_signed} =
      case appup do
        {:generated, _appup} -> {"static", nil, false}
        {:override, override} -> {"override", override, Override.appup_signed?(override)}
      end

    override_file_json = if override_file, do: json_string(override_file), else: "null"

    jellyfish_file =
      """
      {
        "name": #{json_string(app)},
        "type": #{json_string(type)},
        "from": #{json_string(v1)},
        "to": #{json_string(v2)},
        "format_version": #{@jellyfish_json_format_version},
        "generator": #{json_string("jellyfish/#{jellyfish_version()}")},
        "generation_method": #{json_string(generation_method)},
        "override_file": #{override_file_json},
        "appup_signed": #{appup_signed}
      }
      """

    File.mkdir_p!(dir_path)
    remove_stale_appups(app, v2, "#{v1}_to_#{v2}.appup")
    :ok = write_appup("#{dir_path}/#{v1}_to_#{v2}.appup", appup)
    File.write!("#{dir_path}/jellyfish.json", jellyfish_file)
  end

  # rel/appups is kept between builds, and CopyAppup ships whatever it finds there for the
  # version being released. An appup an earlier build wrote for this version, from a version
  # this build is not upgrading from, would go into the release as if it were this upgrade:
  # a dependency that has not moved since would be announced as moving in every release
  defp remove_stale_appups(app, v2, keep) do
    dir_path = Path.join(["rel", "appups", "#{app}"])

    stale =
      "#{dir_path}/*_to_#{v2}.appup"
      |> Path.wildcard()
      |> Enum.reject(&(Path.basename(&1) == keep))

    Enum.each(stale, &File.rm!/1)

    # The metadata describes the last appup written, which no longer exists
    if stale != [] and is_nil(keep), do: File.rm("#{dir_path}/jellyfish.json")

    :ok
  end

  defp write_appup(path, {:generated, appup}), do: write_term(path, appup)

  # Copied and not written again, so the comments that say why it was written by hand
  # reach the release
  defp write_appup(path, {:override, override}), do: File.cp!(override, path)

  defp jellyfish_version do
    ensure_app_loaded!(:jellyfish)
    app_vsn(:jellyfish)
  end

  # Jason is not a dependency of this library, since the compiler it ships is used by
  # projects that should not have to add one just for this file to be written.
  defp json_string(value) do
    escaped =
      value
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"#{escaped}\""
  end

  defp read_terms(path) when is_binary(path) do
    case :file.consult(path) do
      {:ok, _} = result ->
        result

      {:error, reason} ->
        {:error, {:read_terms, :file, reason}}
    end
  end

  @spec sort_versions([binary]) :: [binary]
  defp sort_versions(versions) do
    versions
    |> classify_versions()
    |> parse_versions()
    |> Enum.sort(&compare_versions/2)
    |> Enum.map(&elem(&1, 0))
  end

  @git_describe_pattern ~r/(?<ver>\d+\.\d+\.\d+)-(?<commits>\d+)-(?<sha>[A-Ga-g0-9]+)/
  defp classify_versions([]), do: []

  defp classify_versions([ver | versions]) when is_binary(ver) do
    # Special handling for git-describe versions
    compare_ver =
      case Regex.named_captures(@git_describe_pattern, ver) do
        nil ->
          {:standard, ver}

        %{"ver" => version, "commits" => n, "sha" => sha} ->
          {:describe, <<version::binary, ?+, n::binary, ?-, sha::binary>>, String.to_integer(n)}
      end

    [{ver, compare_ver} | classify_versions(versions)]
  end

  defp parse_versions([]),
    do: []

  defp parse_versions([{raw, {:standard, ver}} | versions]) when is_binary(ver) do
    [{raw, parse_version(ver), 0} | parse_versions(versions)]
  end

  defp parse_versions([{raw, {:describe, ver, commits_since}} | versions]) when is_binary(ver) do
    [{raw, parse_version(ver), commits_since} | parse_versions(versions)]
  end

  defp parse_version(ver) when is_binary(ver) do
    parsed = Version.parse!(ver)
    {:v, parsed}
  rescue
    Version.InvalidVersionError ->
      {:other, ver}
  end

  defp compare_versions({_, {:v, v1}, v1_commits_since}, {_, {:v, v2}, v2_commits_since}) do
    case Version.compare(v1, v2) do
      :gt ->
        true

      :lt ->
        false

      :eq ->
        # Same version, so compare any incremental changes
        # This is based on the describe syntax, but is defaulted to 0
        # for non-describe versions
        v1_commits_since > v2_commits_since
    end
  end

  defp compare_versions({_, {_, v1}, _}, {_, {_, v2}, _}), do: v1 > v2

  defp write_term(path, term) do
    path = String.to_charlist(path)
    contents = :io_lib.fwrite(~c"~p.\n", [term])

    case :file.write_file(path, contents, encoding: :utf8) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, {:write_terms, :file, reason}}
    end
  end
end

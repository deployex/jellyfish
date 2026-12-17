defmodule Jellyfish.Releases.Override do
  @moduledoc """
  An appup written by hand, that the release uses in place of the generated one.

  Jellyfish writes an appup from what changed in the compiled modules. It cannot see what a
  release changes around them: a process that exists in one version and not in the other,
  a supervisor whose `init/1` cannot run twice, a different shape of the data that
  processes share. An upgrade like that needs other instructions, usually to stop the
  processes, load the code and start them again, and somebody has to write them.

  An override is where they go. It is a file in the repository, reviewed as code is:

      rel/appup_overrides/<application>/<from>_to_<to>.appup

  for example `rel/appup_overrides/finch/0.24.0_to_0.25.0.appup`. When the release is built
  for exactly that upgrade of that application, the file is used as it is, comments
  included, and nothing is generated for it. Any other upgrade ignores it, so an override
  can stay in the repository after it has served.

  In an umbrella project, the directory is looked for in the child application that is
  being compiled and then in the root of the umbrella.

  The file holds one appup term, for the two versions its name says:

      %% Why the generated instructions do not work, and what these do instead.
      {"0.25.0",
       [{"0.24.0", [{stop, ['Elixir.Finch']}, {load_module, 'Elixir.Finch'}, {start, ['Elixir.Finch']}]}],
       [{"0.24.0", [{stop, ['Elixir.Finch']}, {load_module, 'Elixir.Finch'}, {start, ['Elixir.Finch']}]}]}.

  A file that cannot be read, or that is for other versions than its name says, fails the
  build: a release that silently fell back to the generated appup would be the one the
  override was written to avoid.

  ## Signed overrides

  An override can carry a signature, so a build can trust where it came from, not just
  that it parses. The signature lives beside the override, in a second file with the same
  name and a `.sig` extension:

      rel/appup_overrides/finch/0.24.0_to_0.25.0.appup
      rel/appup_overrides/finch/0.24.0_to_0.25.0.appup.sig

  The `.sig` file holds a base64-encoded Ed25519 signature of the override's exact bytes.
  When it is present, `find/4` verifies it against every key configured under
  `:trusted_signing_keys`, and fails the build if none of them match - a signed override
  that does not verify is treated the same as one that cannot be read:

      config :jellyfish,
        trusted_signing_keys: [Base.decode16!("...", case: :lower)]

  A key does not have to be configured by hand: when `:recipe_provider` (see below) is set
  to a module that implements the optional `signing_keys/0` callback, those keys are
  trusted too, in addition to any configured under `:trusted_signing_keys`.

  An override with no `.sig` file is used exactly as it always has been - nothing here
  changes unless a `.sig` file is actually present. To require every override to carry one,
  set:

      config :jellyfish, require_signed_overrides: true

  which fails the build on an override that is missing its signature, not only on one
  whose signature is wrong.

  ## Fetching one at build time

  An override does not have to already be in the repository. `Jellyfish.Releases.RecipeProvider`
  is an extension point a build can configure to fetch one on demand, writing it to
  `local_path/3` - from there, it is read and verified exactly like one checked in by hand.
  """

  @dir Path.join("rel", "appup_overrides")

  @doc """
  The directory overrides are kept in, relative to the project.
  """
  @spec dir() :: String.t()
  def dir, do: @dir

  @doc """
  Looks for the override of the upgrade of `app` from `v1` to `v2`.

  Returns the path of the file when there is one, it holds an appup for those versions,
  and - when it is signed - its signature verifies. Returns `:none` when there is no file,
  and an error when the file is not usable.
  """
  @spec find(atom(), String.t(), String.t(), [String.t()]) ::
          {:ok, String.t()} | :none | {:error, term()}
  def find(app, v1, v2, roots \\ roots()) do
    roots
    |> Enum.map(&Path.join([&1, @dir, "#{app}", "#{v1}_to_#{v2}.appup"]))
    |> Enum.find(&File.regular?/1)
    |> case do
      nil ->
        :none

      path ->
        with {:ok, _} = ok <- validate(path, v1, v2),
             :ok <- verify_signature(path) do
          ok
        end
    end
  end

  @doc """
  Whether this override has a `.sig` file beside it.

  This only reports that a signature is present, not that it is valid - by the time this
  is useful to ask, `find/4` has already verified it or the build has already failed.
  """
  @spec appup_signed?(String.t()) :: boolean()
  def appup_signed?(path), do: File.regular?(path <> ".sig")

  @doc """
  Where a `Jellyfish.Releases.RecipeProvider` should write the override for this upgrade.

  Writing the appup, and its `.sig` when there is one, to this path makes `find/4` pick it
  up on the next call exactly as if it had been checked into the repository by hand.
  """
  @spec local_path(atom(), String.t(), String.t()) :: String.t()
  def local_path(app, v1, v2),
    do: Path.join([File.cwd!(), @dir, "#{app}", "#{v1}_to_#{v2}.appup"])

  ### ==========================================================================
  ### Private functions
  ### ==========================================================================

  # The project being compiled, and the root of the umbrella it is a child of
  defp roots do
    root =
      case Mix.Project.config()[:lockfile] do
        lockfile when is_binary(lockfile) -> lockfile |> Path.expand() |> Path.dirname()
        _no_lockfile -> File.cwd!()
      end

    Enum.uniq([File.cwd!(), root])
  end

  defp validate(path, v1, v2) do
    from = String.to_charlist(v1)
    to = String.to_charlist(v2)

    case :file.consult(String.to_charlist(path)) do
      {:ok, [{^to, [{^from, up}], [{^from, down}]}]} when is_list(up) and is_list(down) ->
        {:ok, path}

      # One upgrade and one downgrade, both for the version of its name, are what is expected
      {:ok, [{other_to, up, down}]} when is_list(up) and is_list(down) ->
        got = [to: version(other_to), upgrade_from: versions(up), downgrade_to: versions(down)]
        expected = [to: v2, upgrade_from: [v1], downgrade_to: [v1]]

        {:error,
         {:appups,
          {:invalid_override, path, {:mismatched_versions, [expected: expected, got: got]}}}}

      {:ok, _terms} ->
        {:error, {:appups, {:invalid_override, path, :not_an_appup}}}

      {:error, reason} ->
        {:error, {:appups, {:invalid_override, path, reason}}}
    end
  end

  defp verify_signature(path) do
    if appup_signed?(path) do
      verify_present_signature(path)
    else
      if require_signed_overrides?() do
        {:error, {:appups, {:invalid_override, path, :missing_required_signature}}}
      else
        :ok
      end
    end
  end

  defp verify_present_signature(path) do
    with {:ok, encoded} <- File.read(path <> ".sig"),
         {:ok, signature} <- Base.decode64(String.trim(encoded)),
         {:ok, contents} <- File.read(path),
         true <- verified_by_any_key?(contents, signature) do
      :ok
    else
      _ -> {:error, {:appups, {:invalid_override, path, :signature_verification_failed}}}
    end
  end

  defp verified_by_any_key?(contents, signature) do
    Enum.any?(trusted_keys(), &verify_with_key?(contents, signature, &1))
  end

  # A key configured by hand, or returned by a provider's signing_keys/0, that is not a
  # well-formed 32-byte Ed25519 public key would otherwise make :crypto.verify raise,
  # crashing the build instead of just failing this one check.
  defp verify_with_key?(contents, signature, key) when is_binary(key) and byte_size(key) == 32 do
    :crypto.verify(:eddsa, :none, contents, signature, [key, :ed25519])
  end

  defp verify_with_key?(_contents, _signature, _key), do: false

  defp require_signed_overrides?,
    do: Application.get_env(:jellyfish, :require_signed_overrides, false)

  defp trusted_keys do
    Application.get_env(:jellyfish, :trusted_signing_keys, []) ++ provider_signing_keys()
  end

  defp provider_signing_keys do
    case Application.get_env(:jellyfish, :recipe_provider) do
      nil ->
        []

      provider ->
        if Code.ensure_loaded?(provider) and function_exported?(provider, :signing_keys, 0) do
          provider.signing_keys()
        else
          []
        end
    end
  end

  defp versions(entries), do: Enum.map(entries, &version/1)

  defp version({version, _instructions}), do: version(version)
  defp version(version) when is_list(version), do: List.to_string(version)
  defp version(other), do: other
end

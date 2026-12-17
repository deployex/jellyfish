defmodule Jellyfish.Releases.RecipeProvider do
  @moduledoc """
  An extension point for fetching an override Jellyfish does not have locally.

  Jellyfish only reads overrides that are already checked into the repository, at
  `rel/appup_overrides/<application>/<from>_to_<to>.appup` (see `Jellyfish.Releases.Override`).
  A recipe provider is a module that can produce one of these on demand instead, for
  example by downloading a vetted appup for a known open-source dependency from a private
  catalog.

  Jellyfish never calls out to a provider unless one is configured:

      config :jellyfish, recipe_provider: MyApp.RecipeProvider

  When `Mix.Tasks.Compile.GenAppup` does not find an override for an upgrade, and a
  provider is configured, it calls `fetch/3` before generating one. A provider that
  fetches successfully writes the appup - and, when it has one, a `.sig` beside it - to
  `Jellyfish.Releases.Override.local_path/3` for that app and version pair, exactly where a
  developer would have checked one in by hand. Jellyfish then verifies and uses it exactly
  like any other override, signed or not.

  Nothing requires a provider: Jellyfish builds exactly as it does today when
  `:recipe_provider` is unset. And a provider that errors or has nothing for this jump
  falls back to the normal generated appup rather than failing the build, so a provider
  that is unreachable, or simply has no recipe for this particular jump, never blocks a
  release on its own.
  """

  @doc """
  Fetches an override for the upgrade of `app` from `v1` to `v2`, writing it to
  `Jellyfish.Releases.Override.local_path/3`.

  Returns `:ok` when a file was written there and is ready to be read back, `:not_found`
  when the provider has nothing for this jump, and `{:error, reason}` to fail the build -
  reserved for a recipe that exists but could not be delivered safely (a signature that
  did not verify on the way in, for example), not for "nothing to offer".
  """
  @callback fetch(app :: atom(), v1 :: String.t(), v2 :: String.t()) ::
              :ok | :not_found | {:error, term()}

  @doc """
  The public keys a recipe this provider fetches is expected to be signed with.

  Optional - a provider that does not sign what it fetches can skip this entirely. When
  it is implemented, `Jellyfish.Releases.Override` trusts these keys in addition to
  whatever is configured under `:trusted_signing_keys`, so a team using a provider's
  signed recipes does not also have to track and paste in its public key by hand, and
  a key rotation on the provider's side takes effect the moment that provider itself is
  upgraded - no config change needed on this end.
  """
  @callback signing_keys() :: [binary()]

  @optional_callbacks signing_keys: 0
end

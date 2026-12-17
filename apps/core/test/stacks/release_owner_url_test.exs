defmodule Stacks.ReleaseOwnerUrlTest do
  # Touches the process-global DATABASE_URL env and :core application config, so
  # it must not run concurrently with other tests.
  use ExUnit.Case, async: false

  alias Stacks.Release

  # A bare module that is never started as a process, so
  # `refuse_if_already_started!` sees `GenServer.whereis/1` == nil and the config
  # swap proceeds without a running pool or any DB connection.
  defmodule UnstartedRepo do
  end

  test "with_owner_repo_config strips libpq-only params Postgrex rejects from the owner url" do
    # A Neon connstring carries `?channel_binding=require&sslmode=require`. This
    # path writes the repo `url:` EXPLICITLY from DATABASE_URL, overriding the
    # sanitised runtime.exs config — so without the strip the deployed
    # release_command migrate reconnects with the string channel_binding that
    # Postgrex 0.20+ rejects (ArgumentError). Regression guard for that.
    prev = System.get_env("DATABASE_URL")

    System.put_env(
      "DATABASE_URL",
      "postgres://u:p@ep-x-pooler.us-east-2.aws.neon.tech:5432/neondb?sslmode=require&channel_binding=require&options=endpoint%3Dep-x"
    )

    on_exit(fn ->
      case prev do
        nil -> System.delete_env("DATABASE_URL")
        value -> System.put_env("DATABASE_URL", value)
      end
    end)

    url =
      Release.with_owner_repo_config(UnstartedRepo, fn ->
        Application.get_env(:core, UnstartedRepo)[:url]
      end)

    refute url =~ "channel_binding"
    refute url =~ "sslmode"
    # Everything else (host, db, and a Neon options=endpoint) is preserved.
    assert url ==
             "postgres://u:p@ep-x-pooler.us-east-2.aws.neon.tech:5432/neondb?options=endpoint%3Dep-x"
  end
end

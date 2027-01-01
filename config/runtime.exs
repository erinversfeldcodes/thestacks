import Config

if config_env() == :test do
else
  cloak_key =
    System.get_env("CLOAK_KEY") ||
      raise "environment variable CLOAK_KEY is missing. Generate with: :crypto.strong_rand_bytes(32) |> Base.encode64()"

  config :core, Stacks.Vault,
    ciphers: [
      default: {
        Cloak.Ciphers.AES.GCM,
        tag: "AES.GCM.V1", key: Base.decode64!(cloak_key), iv_length: 12
      }
    ]

  vision_hmac_secret =
    System.get_env("VISION_HMAC_SECRET") ||
      raise "environment variable VISION_HMAC_SECRET is missing."

  if byte_size(String.trim(vision_hmac_secret)) < 16 do
    raise "VISION_HMAC_SECRET must be at least 16 characters."
  end

  config :core, :vision_hmac_secret, vision_hmac_secret

  if guardian_secret = System.get_env("GUARDIAN_SECRET_KEY") do
    config :core, Stacks.Accounts.Guardian, issuer: "stacks", secret_key: guardian_secret
  end

  # ⚠️ Optional on purpose, and WIRED NOWHERE until 2026-11-20: the resolver
  # has read `:google_books_api_key` since April while no environment ever
  # set it — so every GB fallback in every deployment rode the anonymous
  # per-IP quota, and the cascade eval watched the same five OL-miss cases
  # 429 out of Google Books on three consecutive full runs. Unset, behavior
  # is exactly the unkeyed status quo.
  if google_books_key = System.get_env("GOOGLE_BOOKS_API_KEY") do
    config :core, :google_books_api_key, google_books_key
  end

  if google_books_key = System.get_env("GOOGLE_BOOKS_API_KEY") do
    config :core, :google_books_api_key, google_books_key
  end

  if brave_key = System.get_env("BRAVE_SEARCH_API_KEY") do
    config :core, :brave_search_api_key, brave_key
  end

  if together_key = System.get_env("VISION_TOGETHER_API_KEY") do
    config :core, :vision_together_api_key, together_key
  end

  metrics_query_url =
    System.get_env("STACKS_METRICS_QUERY_URL") || System.get_env("STACKS_METRICS_PUSH_URL")

  config :core, :metrics_query_url, metrics_query_url

  # One rule for all eight rate-limit ceilings: each is overridable by
  # RATE_LIMIT_<BUCKET> and defaults (in the limiter) to its compiled figure.
  # Built in one loop rather than per bucket, so no bucket is left fixed in code
  # while looking tunable, and none reads a key nothing writes.
  rate_limit_overrides =
    for {bucket, env} <- [
          auth: "RATE_LIMIT_AUTH",
          password_change: "RATE_LIMIT_PASSWORD_CHANGE",
          public: "RATE_LIMIT_PUBLIC",
          admin: "RATE_LIMIT_ADMIN",
          e2e_helper: "RATE_LIMIT_E2E_HELPER",
          upload: "RATE_LIMIT_UPLOAD",
          social: "RATE_LIMIT_SOCIAL",
          feedback: "RATE_LIMIT_FEEDBACK"
        ],
        raw = System.get_env(env),
        raw != nil do
      {:"rate_limit_#{bucket}", String.to_integer(raw)}
    end

  if rate_limit_overrides != [] do
    config :core, rate_limit_overrides
  end

  # ⛔ THE BACKEND IS A DELIBERATE STATEMENT, NEVER INFERRED FROM A CREDENTIAL.
  # The reasoning, the two measured failures it prevents, and why `Local` stays
  # a legitimate production choice all live in `Stacks.Storage.Selection` —
  # along with a test per branch, including the two that refuse to boot. A
  # config file is the one place where "it looked right" is the only available
  # check, and this one had been wrong in production for seven months.
  # ⛔ THE BOOTSTRAP EVALUATES THIS FILE BEFORE THE APP EXISTS, and this line
  # assumed otherwise. `scripts/gen-ecto-proto.sh` falls back to script mode
  # when `core` cannot compile yet — which is the NORMAL state on a cold
  # checkout, because the schemas it is about to generate are what `core`
  # needs to compile. In that mode `mix` still loads this file, and
  # `Stacks.Storage.Selection` has not been compiled, so CI died with
  # "module is not available" on a line that works on every warm machine.
  #
  # ⚖️ The module stays the home of the decision — the comment above is right
  # that a config file is the one place where "it looked right" is the only
  # available check. What changes is that this file now tolerates being read
  # before the app is loadable, which the bootstrap already does for secrets
  # by exporting dummies. A module is the one thing an env var cannot stand in
  # for.
  #
  # ⚠️ AND THE SKIP IS LOUD IN THE ONE PLACE IT MUST NEVER HAPPEN. Silently
  # leaving storage unconfigured is how a tolerant default turns a broken
  # deployment into an invisible one, so prod refuses to boot instead.
  # ⚖️ True only inside a started release. `:application.get_key/2` answers from
  # the loaded application controller, which a release has and a `mix run`
  # bootstrap does not — so this separates "the app is up and something is
  # wrong" from "the app does not exist yet".
  # ⚠️ AND THE SECOND CONDITION THIS USED TO CARRY WAS A TAUTOLOGY. It also
  # asked `:code.is_loaded(Stacks.Storage.Selection) != false` — but this
  # predicate is only consulted on the branch where `Code.ensure_loaded?/1`
  # has already returned false, so that conjunct was always false and the
  # raise below was unreachable. A guard that cannot fire is the shape this
  # whole session has been finding; it does not stop being one because I wrote
  # it while fixing another.
  release_is_running? = fn ->
    match?({:ok, _}, :application.get_key(:core, :vsn))
  end

  storage_decision =
    if Code.ensure_loaded?(Stacks.Storage.Selection) do
      Stacks.Storage.Selection.choose(System.get_env(), config_env() == :prod)
    else
      # ⛔ `config_env() == :prod` IS NOT THE QUESTION, AND ASKING IT BROKE THE
      # PRODUCTION IMAGE BUILD. `deploy/Dockerfile.core` sets `MIX_ENV=prod`
      # and then runs the proto bootstrap, so the release BUILD reads this file
      # in :prod before `core` has compiled — the exact state this branch
      # exists for. Raising there failed `docker build`, and `-q` hid the
      # reason, so it surfaced only as "process /bin/sh -c ... did not
      # complete successfully".
      #
      # ⚖️ The distinguishing fact is not the environment but whether the
      # RELEASE IS RUNNING. `:code.is_loaded/1` on a module every release
      # carries answers that: at boot the application is loaded and
      # `Selection` resolves, so this branch is unreachable; during a build
      # nothing is loaded yet. A boot that genuinely cannot see the module will
      # fail at the first storage call rather than here, which is worse than a
      # raise and is why the check is kept at all — it is just keyed on
      # something true.
      if release_is_running?.() do
        raise """
        Stacks.Storage.Selection is not loadable while a release is running.

        A running release is fully compiled, so an unloadable module here means the
        release is broken rather than bootstrapping. Refusing to continue instead of
        defaulting the storage backend, because the default would be silent and wrong.
        """
      end

      :bootstrap
    end

  case storage_decision do
    # The proto-codegen bootstrap: no storage is configured because none is
    # used — it generates schemas and exits.
    :bootstrap ->
      :ok

    {:ok, {:r2, r2}} ->
      config :core, :storage, Stacks.Storage.R2
      config :core, :r2_bucket, r2[:bucket]

      config :ex_aws,
        access_key_id: r2[:access_key_id],
        secret_access_key: r2[:secret_access_key],
        region: "auto"

      config :ex_aws, :s3,
        scheme: "https://",
        host: "#{r2[:account_id]}.r2.cloudflarestorage.com",
        region: "auto"

    {:ok, {:local, local}} ->
      config :core, :storage, Stacks.Storage.Local

      if dir = local[:upload_dir] do
        config :core, :upload_dir, dir
      end

    {:error, message} ->
      raise message
  end

  # How long a mailed GDPR export link — and the stored copy behind it — lives.
  if export_ttl = System.get_env("EXPORT_TTL_SECONDS") do
    config :core, :export_ttl_seconds, String.to_integer(export_ttl)
  end

  if scraper_hmac = System.get_env("SCRAPER_HMAC_SECRET") do
    config :core, :scraper_hmac_secret, scraper_hmac
  end

  if scraper_url = System.get_env("SCRAPER_SERVICE_URL") do
    config :core, :scraper_service_url, scraper_url
  end

  if searxng_url = System.get_env("SEARXNG_URL") do
    config :core, :searxng_url, searxng_url
  end

  if System.get_env("SMOKE_TESTS_ENABLED") in ~w(true 1) do
    config :core, :smoke_tests_enabled, true
  end

  config :core, :age_gating_enabled, System.get_env("AGE_GATING_ENABLED") == "true"

  config :core, :invite_only_registration, System.get_env("INVITE_ONLY_REGISTRATION") == "true"

  config :core, :metrics_scrape_token, System.get_env("METRICS_SCRAPE_TOKEN")

  config :core, :metrics_push_url, System.get_env("STACKS_METRICS_PUSH_URL")

  # Flycast health URL of the log shipper; the telemetry keepalive pings it so
  # the shipper wakes/sleeps with this app (unset = no shipper, ping disabled)
  config :core, :log_shipper_keepalive_url, System.get_env("LOG_SHIPPER_KEEPALIVE_URL")

  # AI spend caps, env-configurable at runtime so a ceiling can be changed
  # WITHOUT a rebuild. Defaults live in config.exs; only keys whose env var is
  # set override them.
  #
  # ⚠️ UNITS, RECONCILED HERE ONCE. The env vars and config are in CENTS
  # (monthly 5000 = $50, the total inference budget); the Spend ledger and the
  # ceiling comparison are in MICRO-CENTS, converted a single time in
  # `Stacks.AI.Budget`. `AI_BUDGET_ALERT_PCT` is a FRACTION (0.8 = warn at 80%
  # of a cap, before the hard stop), not a percent integer.
  ai_budget_env =
    for {env, key, parse} <- [
          {"AI_DAILY_LIMIT_CENTS", :daily_limit_cents, &String.to_integer/1},
          {"AI_MONTHLY_LIMIT_CENTS", :monthly_limit_cents, &String.to_integer/1},
          {"AI_BUDGET_ALERT_PCT", :alert_pct, &elem(Float.parse(&1), 0)}
        ],
        raw = System.get_env(env),
        is_binary(raw) and raw != "" do
      {key, parse.(raw)}
    end

  if ai_budget_env != [] do
    config :core,
           :ai_budget,
           Keyword.merge(Application.get_env(:core, :ai_budget, []), ai_budget_env)
  end

  grafana_host = System.get_env("GRAFANA_HOST")
  grafana_token = System.get_env("GRAFANA_AUTH_TOKEN")

  if grafana_host && grafana_token && grafana_host != "" && grafana_token != "" do
    config :core, Core.PromEx,
      grafana: [
        host: grafana_host,
        auth_token: grafana_token,
        upload_dashboards_on_start: true
      ]
  end
end

present? = fn name -> (System.get_env(name) || "") != "" end

if domain = System.get_env("CANONICAL_DOMAIN") do
  config :core, :canonical_domain, domain
end

resend_configured? = System.get_env("EMAIL_PROVIDER") == "resend" && present?.("RESEND_API_KEY")

real_send? =
  resend_configured? && (config_env() != :test || present?.("TEST_EMAIL_RECIPIENT"))

if real_send? do
  config :core, Stacks.Email.Mailer,
    adapter: Swoosh.Adapters.Resend,
    api_key: System.get_env("RESEND_API_KEY")
end

if config_env() == :prod do
  # ⛔ FAIL CLOSED ON THE SESSION SIGNING KEY. The override above is written as
  # `if guardian_secret = System.get_env(...)`, so an absent variable is not an
  # error there — it silently leaves the compile-time default in place, and that
  # default is a literal committed to this repository. A production node booted
  # that way would sign and accept session tokens under a publicly known key,
  # which is forgeable by anyone who can read the source.
  #
  # ⚠️ The permissive form is CORRECT for dev and must stay: dev deliberately
  # runs on the committed default so a fresh clone works. What was missing is
  # the half that makes prod different, and the two secrets immediately above
  # (`CLOAK_KEY`, `VISION_HMAC_SECRET`) already have it — they raise. This is
  # the same ruling applied to the third one.
  System.get_env("GUARDIAN_SECRET_KEY") ||
    raise """
    environment variable GUARDIAN_SECRET_KEY is missing.
    It signs session tokens. Without it the node falls back to the default
    committed in config.exs, which is public, so every session token would be
    forgeable. Generate with: openssl rand -base64 48
    """

  # Postgrex 0.20+ strictly validates several connection options, and Ecto parses
  # a URL's query string into those opts AS STRINGS. A Neon connstring carries
  # `?sslmode=require&channel_binding=require`, so `channel_binding` reaches
  # Postgrex as the string "require", which it rejects with
  # `ArgumentError: expected :channel_binding to be :prefer, :require or :disable`.
  # Both are libpq params Postgrex does not consume — TLS is configured by `ssl:`
  # below and channel binding is negotiated automatically — so strip them, keeping
  # any other query params (e.g. a Neon `options=endpoint=…`).
  strip_libpq_query = fn
    nil ->
      nil

    url ->
      uri = URI.parse(url)

      case uri.query do
        nil ->
          url

        query ->
          kept = query |> URI.decode_query() |> Map.drop(["channel_binding", "sslmode"])
          URI.to_string(%{uri | query: if(kept == %{}, do: nil, else: URI.encode_query(kept))})
      end
  end

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  database_url = strip_libpq_query.(database_url)

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # ⚠️ TWO ROLES, deliberately, and the split is the point.
  #
  # `DATABASE_URL` keeps its existing meaning: the OWNER connection. Migrations
  # need it (DDL requires ownership), `Stacks.Release` uses it explicitly, and
  # every script and workflow that already composes it is unaffected.
  #
  # `APP_DATABASE_URL` is the least-privilege RUNTIME connection — the
  # `stacks_app` role `docs/rls-design.md` specifies, which holds CRUD on `op`,
  # SELECT on `marts` and INSERT-only on `audit`, and against which the RLS
  # policies are evaluated. Until it exists, every one of those grants is
  # decorative, because nothing connects as the role that has them.
  #
  # ⚠️ **The fallback is what makes this safe to merge.** Unset, the runtime
  # pools use the owner URL and behaviour is byte-identical to before — so the
  # change is inert on arrival and switching is an operator action (set one Fly
  # secret), not a deploy. Reverting is unsetting it. That matters because this
  # campaign merges in one go: a change that only takes effect when a secret is
  # added cannot be the thing that breaks the merge.
  #
  # ⚠️ Before setting it, `stacks_app` must actually be able to serve. Verified
  # on the development database: 49 of 49 `op` base tables grant it
  # SELECT/INSERT/UPDATE/DELETE, `ALTER DEFAULT PRIVILEGES` covers future tables
  # (`stacks_app=arwd`), and there are zero sequences needing USAGE. The
  # `:deployed_only` role suite asserts the same against a real stack — run it
  # against the target before flipping the secret, not after.
  app_database_url = strip_libpq_query.(System.get_env("APP_DATABASE_URL") || database_url)

  # Pool sizes are dimensioned for the real workload (a handful of users +
  # probe traffic on a scale-to-zero app), and their sum must stay under the
  # database's connection cap at the smallest compute size — Neon allows
  # ~112 connections at 0.25 CU, and every boot opens all pools at once
  # against a just-woken database.
  config :core, Core.Repo,
    url: app_database_url,
    ssl: true,
    parameters: [search_path: "public,op"],
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: maybe_ipv6

  config :core, Core.ObanRepo,
    url: app_database_url,
    ssl: true,
    parameters: [search_path: "public,op"],
    pool_size: String.to_integer(System.get_env("OBAN_POOL_SIZE") || "20"),
    socket_options: maybe_ipv6

  if System.get_env("PHX_SERVER") do
    vision_service_url =
      System.get_env("VISION_SERVICE_URL") ||
        raise "environment variable VISION_SERVICE_URL is missing."

    config :core, :vision_service_url, vision_service_url

    # The writing-assistant DIALOGUE seam, chosen at runtime. THIS root
    # runtime.exs is the one the umbrella release evaluates (the app-level
    # apps/core/config/runtime.exs is not), so the switch must live here beside
    # the vision config. The compile-time default (config.exs) is Together, which
    # leaves its other callers untouched; a deploy that serves the dialogue from
    # the Modal-hosted local model sets DIALOGUE_PROVIDER=modal + DIALOGUE_SERVICE_URL.
    if dialogue_url = System.get_env("DIALOGUE_SERVICE_URL") do
      config :core, :dialogue_service_url, dialogue_url
    end

    if System.get_env("DIALOGUE_PROVIDER") == "modal" do
      config :core, :dialogue_client, Stacks.AI.ModalDialogueClient
    end

    # Text-LLM inference — source scoring, book association, and the writing-
    # assistant eval judge — routes to the Modal-served open model (Qwen2.5-32B)
    # when LLM_SERVICE_URL is set; the Together account has no serverless access.
    # Both the inference client AND the judge client switch, and `:together_model`
    # is set to the model the Modal app actually serves so `op.llm_call_log.model`
    # names what ran. Falls back to the compile-time Together default otherwise.
    # See docs/ai-inference.md.
    if llm_url = System.get_env("LLM_SERVICE_URL") do
      config :core, :llm_service_url, llm_url
      config :core, :together_client, Stacks.AI.ModalLLMClient
      config :core, :assistant_judge_client, Stacks.AI.ModalLLMClient
      config :core, :together_model, System.get_env("LLM_MODEL", "Qwen/Qwen2.5-32B-Instruct")
    end

    secret_key_base =
      System.get_env("SECRET_KEY_BASE") ||
        raise """
        environment variable SECRET_KEY_BASE is missing.
        You can generate one by calling: mix phx.gen.secret
        """

    host = System.get_env("PHX_HOST") || "readinginthestacks.com"
    port = String.to_integer(System.get_env("PORT") || "4000")

    config :core, CoreWeb.Endpoint,
      url: [host: host, port: 443, scheme: "https"],
      http: [
        ip: {0, 0, 0, 0, 0, 0, 0, 0},
        port: port
      ],
      secret_key_base: secret_key_base

    # ⛔ `upload_dir` IS NOT SET HERE, AND THAT IS THE WHOLE POINT.
    #
    # This line used to read `config :core, upload_dir: "/tmp/uploads"`, which
    # ran on every released server and threw away the directory
    # `Stacks.Storage.Selection` had just derived from `UPLOAD_DIR`, ~190 lines
    # above. MEASURED on a preview, 2026-11-07: `deploy-stack.sh` declared
    # `UPLOAD_DIR=/app/uploads`, the selector accepted it, and the booting node
    # announced `upload_dir: /tmp/uploads`.
    #
    # ⚠️ That is the exact failure the selector exists to prevent, reinstated
    # one screen later by a literal. The selector refuses to boot a deployed
    # build whose local backend names no durable location — and then this line
    # silently redirected the bytes to a path that is NOT a volume (`df` reports
    # `/tmp` and `/app` both on the container's overlay root), so an operator who
    # attached a volume and declared it correctly would still have lost every
    # upload on the next machine replacement, with a successful boot and a
    # satisfied guard either side of the loss.
    #
    # ⚖️ The directory now has exactly one source: whatever the reader of
    # `UPLOAD_DIR` decided, honoured by the selector. A released server that
    # names no durable location does not start.

    if System.get_env("EMAIL_PROVIDER") == "resend" do
      config :core, Stacks.Email.Mailer,
        adapter: Swoosh.Adapters.Resend,
        api_key: System.fetch_env!("RESEND_API_KEY")
    end

    if from = System.get_env("EMAIL_FROM") do
      config :core, :email_from, {"The Stacks", from}
    end

    if fly_app = System.get_env("FLY_APP_NAME") do
      config :libcluster,
        topologies: [
          fly: [
            strategy: Cluster.Strategy.DNSPoll,
            config: [
              polling_interval: 5_000,
              query: "#{fly_app}.internal",
              node_basename: fly_app
            ]
          ]
        ]
    end
  end
end

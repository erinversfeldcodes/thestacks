import Config

# The writing-assistant DIALOGUE seam is chosen at runtime. The compile-time
# default (config.exs) is Together, which leaves its OTHER callers — the
# post-book association worker and the source-scoring job — untouched. A deploy
# that serves the dialogue from the Modal-hosted local model sets
# DIALOGUE_PROVIDER=modal and DIALOGUE_SERVICE_URL.
#
# ⚠️ SKIPPED IN :test, deliberately: config/test.exs sets :dialogue_client to
# Stacks.AI.MockDialogueClient at compile time, and runtime config is applied
# AFTER the compile-time files — so without this guard every test would route
# the dialogue to a real client and the mock roster would be silently bypassed.
# The same guard the storage selection used.
if config_env() != :test do
  if url = System.get_env("DIALOGUE_SERVICE_URL") do
    config :core, :dialogue_service_url, url
  end

  if System.get_env("DIALOGUE_PROVIDER") == "modal" do
    config :core, :dialogue_client, Stacks.AI.ModalDialogueClient
  end
end

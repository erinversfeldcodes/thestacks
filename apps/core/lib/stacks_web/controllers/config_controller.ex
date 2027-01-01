defmodule StacksWeb.ConfigController do
  @moduledoc """
      Public runtime configuration for the frontend.

      The SPA has no other way to learn which server-side feature flags are active,
      so `GET /api/config` exposes the small, non-sensitive subset it needs to render
      correctly — currently just whether age-gating is enabled. Unauthenticated and
      safe to cache-bust freely: it contains only boolean flags, never user or
      partner data.

      Keep the payload a flat map so future flags can be added without a new route.
  """

  use CoreWeb, :controller

  alias Stacks.WritingAssistant.Assistant

  @doc """
      GET /api/config — returns the frontend-visible feature-flag map.

      Response: `{"ageGatingEnabled": <boolean>, "inviteOnly": <boolean>,
      "writingAssistantAvailable": <boolean>}` — the flat-map contract, one
      boolean per flag. `writingAssistantAvailable` lets the editor present the
      assistant as disabled-with-reason up front when its dialogue backend is
      unconfigured or in a sustained outage, rather than inviting a turn that
      can only refuse.
  """
  def show(conn, _params) do
    json(conn, %{
      ageGatingEnabled: Stacks.FeatureFlags.age_gating_enabled?(),
      inviteOnly: Stacks.FeatureFlags.invite_only_registration?(),
      writingAssistantAvailable: Assistant.dialogue_available?()
    })
  end
end

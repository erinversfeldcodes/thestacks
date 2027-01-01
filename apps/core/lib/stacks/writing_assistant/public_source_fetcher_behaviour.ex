defmodule Stacks.WritingAssistant.PublicSourceFetcherBehaviour do
  @moduledoc """
      The HTTP fetch seam for the §4c public-source grounding arm.

      Separated from `PublicSources` so tests inject canned pages (no network)
      while the SSRF host guard, the HTML extraction and the orchestration run
      for real. The production implementation is
      `Stacks.WritingAssistant.PublicSources.ReqFetcher`;
      `Stacks.WritingAssistant.MockFetcher` is the test fake.
  """

  @callback fetch(url :: String.t()) :: {:ok, binary()} | {:error, term()}
end

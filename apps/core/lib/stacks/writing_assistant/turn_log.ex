defmodule Stacks.WritingAssistant.TurnLog do
  @moduledoc """
      What a writing-assistant chat turn DID — never what it said.

      ⛔ NO CORPUS TEXT, BY CONSTRUCTION. A turn's prompt and retrieved spans are
      the author's own private writing; §4b requires that corpus kept "out of
      logs, traces, caches, event_log, audit, warehouse". So this row records a
      prompt HASH (answers "same prompt as that one?"), the outcome, whether the
      answer was grounded, HOW MANY spans were retrieved (a count, not the text),
      the model, and the latency. The model's response is a paraphrase of the
      corpus and is NOT stored either. `record/1` hashes the prompt at the
      boundary and drops it — the plaintext never reaches the schema.

      Same deliberate choice as `Stacks.AI.CallLog` ("THE PROMPT IS NEVER
      STORED"), and the reason both are hand-written rather than proto-generated:
      this data must never cross a wire.

      GDPR: PERSONAL (behavioural), carries no corpus content. Erased on account
      deletion by the `user_id` FK CASCADE, and on `writing_assistant` consent
      revocation by `Stacks.Workers.WritingAssistantDataPurgeWorker`. Kept OUT of
      the data export — behavioural usage telemetry with no corpus content, a
      justified diagnostic exclusion (as op.llm_call_log is), still
      erasure-reachable both ways above. Never serialised to event_log, audit, or
      the warehouse.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Core.Repo

  require Logger

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @schema_prefix "op"
  @timestamps_opts [type: :utc_datetime_usec, inserted_at: :created_at]
  @type t :: %__MODULE__{}

  @outcomes ~w(answered refused_ghostwriting refused_verbatim preconditions_missing llm_error)

  schema "writing_assistant_turns" do
    belongs_to :user, Stacks.Accounts.User, type: :binary_id
    field :model, :string
    field :prompt_sha256, :string
    field :outcome, :string
    field :grounded, :boolean
    field :span_count, :integer, default: 0
    field :latency_ms, :integer

    timestamps()
  end

  @doc "The outcomes a turn-log row may record."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc false
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [
      :user_id,
      :model,
      :prompt_sha256,
      :outcome,
      :grounded,
      :span_count,
      :latency_ms
    ])
    |> validate_required([:user_id, :model, :prompt_sha256, :outcome])
    |> validate_inclusion(:outcome, @outcomes)
    |> validate_number(:span_count, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:outcome, name: :outcome_is_known)
  end

  @doc """
      The hash a prompt is stored as. Public because the caller may compute it;
      the prompt should not travel anywhere just to be hashed and dropped.
  """
  @spec hash_prompt(String.t()) :: String.t()
  def hash_prompt(prompt) when is_binary(prompt) do
    :crypto.hash(:sha256, prompt) |> Base.encode16(case: :lower)
  end

  @doc """
      Records one turn, BEST-EFFORT. A logging failure must never take down a
      chat turn that otherwise succeeded, so this rescues and returns `:error`
      rather than raising back into `respond/3`.

      `attrs` carries `user_id`, `model`, `outcome`, and optionally `grounded`,
      `span_count`, `latency_ms`, plus EITHER `:prompt_sha256` OR `:prompt`. A
      `:prompt` is hashed here and discarded — it never reaches the row.
  """
  @spec record(map()) :: {:ok, t()} | :error
  def record(attrs) do
    attrs
    |> normalise_prompt()
    |> then(&changeset(%__MODULE__{}, &1))
    |> Repo.insert()
    |> case do
      {:ok, turn} -> {:ok, turn}
      {:error, _changeset} -> :error
    end
  rescue
    e ->
      Logger.warning("writing-assistant turn log failed: #{Exception.message(e)}")
      :error
  end

  # Hash a plaintext prompt at the boundary and drop it, so the raw text cannot
  # be persisted by accident.
  defp normalise_prompt(%{prompt: prompt} = attrs) when is_binary(prompt) do
    attrs
    |> Map.delete(:prompt)
    |> Map.put(:prompt_sha256, hash_prompt(prompt))
  end

  defp normalise_prompt(attrs), do: attrs
end

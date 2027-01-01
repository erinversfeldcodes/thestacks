defmodule Stacks.WritingAssistant.LoraAdapter do
  @moduledoc """
      Ecto schema for op.lora_adapters — a per-user LoRA fine-tuning adapter
      trained on the author's OWN writing corpus.

      The trained weights MEMORISE the corpus (a canary repeated 16× reproduces
      in full on a 7B LoRA), so the adapter carries the SAME GDPR standing as the
      corpus it was trained on — the most sensitive text the platform holds.
      Treated as SENSITIVE, user-scoped.

      HAND-WRITTEN, not proto.sync-generated: the table is internal GDPR/serving
      infrastructure, never serialised to proto/JSON on the wire, so — like
      op.user_mfa / op.admin_sessions — it has no `proto/persisted.exs` manifest
      entry. Keep the fields in step with the migration by hand.

      The artifact itself (the adapter weights) lives in object storage
      (Modal/R2) at `storage_ref`; this row is the ONLY pointer to that key.

      GDPR: SENSITIVE, user-scoped. Erased on ACCOUNT deletion TWO ways, BOTH
      required because a row cascade cannot delete an object in another system:
      the `op.lora_adapters.user_id` FK is ON DELETE CASCADE (reached by
      `Stacks.GDPR.Deletion`), and `delete_user_data/1` additionally deletes the
      `storage_ref` artifact from object storage BEFORE the cascade removes the
      row. A `writing_assistant` consent revocation likewise purges the adapter:
      `Stacks.Workers.WritingAssistantDataPurgeWorker` removes the weights
      (best-effort) then the row, since the adapter is a derived copy of the
      revoked corpus. Export (`Stacks.GDPR.Export`) carries METADATA ONLY — base_model,
      adapter_version, status, created_at — never the weights. The row/ref never
      reaches event_log, audit, or the warehouse.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @schema_prefix "op"
  @type t :: %__MODULE__{}

  schema "lora_adapters" do
    belongs_to :user, Stacks.Accounts.User, type: :binary_id
    field :storage_ref, :string
    field :base_model, :string
    field :adapter_version, :integer
    field :status, :string, default: "training"

    timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
  end
end

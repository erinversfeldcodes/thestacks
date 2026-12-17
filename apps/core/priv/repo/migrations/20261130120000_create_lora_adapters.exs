defmodule Core.Repo.Migrations.CreateLoraAdapters do
  @moduledoc """
      op.lora_adapters — a per-user LoRA fine-tuning adapter trained on the
      author's OWN writing corpus (the most sensitive text the platform holds).

      The trained weights are a DERIVATIVE of that corpus, not a reference to it:
      research settled that a canary repeated just 16× reproduces in full on a 7B
      LoRA, so a hundred-document corpus over a few epochs crosses that threshold
      for every document. The adapter therefore carries the SAME data
      classification as the text it was trained on — SENSITIVE, user-scoped.

      The artifact itself (the adapter weights) lives in object storage
      (Modal/R2) at `storage_ref`. This row is the ONLY pointer to that key.

      GDPR — erasure reaches it TWO ways, and BOTH are required because a row
      cascade cannot delete an object that lives in another system:
        * the `user_id` FK is ON DELETE CASCADE, so `repo.delete(user)` removes
          the row (the direct-FK erasure schema-guard sees and requires this);
        * `Stacks.GDPR.Deletion.delete_user_data/1` reads each `storage_ref`
          BEFORE the cascade fires and deletes the artifact from storage — once
          the row is gone nothing links the key to this user, or to any user.

      The table is created EMPTY: adapter training is owner-run on Modal and is
      not yet wired. Erasure infrastructure precedes the producer by
      GDPR-by-default discipline, so a trained adapter is reachable by erasure
      the moment one can exist.

      No warehouse reader and no event stream: default privileges on future op
      tables to `stacks_dbt` are revoked (so this is not warehouse-readable), and
      the adapter row/ref is never serialised to event_log, audit, or a dbt model.
  """
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    create table(:lora_adapters, prefix: "op", primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :user_id, references(:users, type: :binary_id, prefix: "op", on_delete: :delete_all),
        null: false

      # Where the trained adapter artifact lives in object storage (Modal/R2).
      # Nullable on purpose: a row is created when training begins and the key is
      # filled in once the weights are persisted. Erasure treats a null ref as
      # "no object to remove", exactly like an uploaded_image with no storage_path.
      add :storage_ref, :text
      add :base_model, :text, null: false
      add :adapter_version, :integer
      add :status, :text, null: false, default: "training"

      timestamps(type: :timestamptz, inserted_at: :created_at)
    end

    create index(:lora_adapters, [:user_id], prefix: "op")

    # The adapter's lifecycle; the database refuses a status it does not know.
    create constraint(:lora_adapters, :status_is_known,
             check: "status IN ('training', 'ready', 'failed', 'superseded')",
             prefix: "op"
           )
  end

  def down do
    execute("SET LOCAL lock_timeout = '5s'")
    execute("SET LOCAL statement_timeout = '30s'")

    drop table(:lora_adapters, prefix: "op")
  end
end

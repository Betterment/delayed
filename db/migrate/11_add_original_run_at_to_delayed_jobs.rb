class AddOriginalRunAtToDelayedJobs < ActiveRecord::Migration[6.0]
  # `original_run_at` records each job's initial `run_at`, which retries keep,
  # and is used only by `Delayed::Monitor`, not for job pickup.
  #
  # You can delete this migration if you do not intend to monitor `original_run_at`.
  def change
    add_column :delayed_jobs, :original_run_at, :datetime, null: true
  end
end

class AddRunByToDelayedJobs < ActiveRecord::Migration[6.0]
  # `run_by` records each job's deadline (its initial `run_at` plus its age
  # alert threshold) and is used only by `Delayed::Monitor`, not for job pickup.
  #
  # You can delete this migration if you do not intend to monitor `run_by`.
  def change
    add_column :delayed_jobs, :run_by, :datetime, null: true
  end
end

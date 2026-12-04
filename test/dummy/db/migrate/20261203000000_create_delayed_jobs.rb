# The table of Delayed Job's Active Record backend, which the Delayed Job tests run their jobs from, as
# its generator creates it.
class CreateDelayedJobs < ActiveRecord::Migration[7.2]
  def change
    create_table :delayed_jobs do |t|
      t.integer :priority, default: 0, null: false
      t.integer :attempts, default: 0, null: false
      t.text :handler, null: false
      t.text :last_error
      t.datetime :run_at
      t.datetime :locked_at
      t.datetime :failed_at
      t.string :locked_by
      t.string :queue
      t.timestamps null: true
    end

    add_index :delayed_jobs, %i[priority run_at], name: "delayed_jobs_priority"
  end
end

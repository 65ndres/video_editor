class Job < ApplicationRecord
  PENDING   = 0
  COMPLETED = 1
  FAILED    = 2

  after_create :schedule_active_job

  def schedule_active_job
    RunScheduledJob.set(wait: 10.seconds).perform_later(self)
  end
end

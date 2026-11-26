class RunScheduledJob < ApplicationJob
  queue_as :default

  # A job that raises or returns without output is marked failed, so callers
  # polling generation_status stop instead of waiting forever.
  def perform(*args)
    job         = args.first
    class_name  = job.class_name
    action_name = job.action_name

    clazz = class_name.constantize
    clazz.send(action_name, job)

    if job.reload.status == Job::PENDING
      Rails.logger.error("RunScheduledJob #{action_name} job=#{job.id} finished without output, marking failed")
      job.update(status: Job::FAILED)
    end
  rescue => e
    Rails.logger.error("RunScheduledJob #{action_name} job=#{job&.id} failed: #{e.class}: #{e.message}")
    job&.update(status: Job::FAILED)
  end
end

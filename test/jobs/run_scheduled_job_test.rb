require "test_helper"
require "minitest/mock"

class RunScheduledJobTest < ActiveJob::TestCase
  test "marks the job failed when the action raises" do
    job = Job.create!(gen_id: SecureRandom.uuid, action_name: "generate_scene_video",
                      class_name: "ReelGenerator::VideoService", params_sent: {}, status: Job::PENDING)

    ReelGenerator::VideoService.stub(:generate_scene_video, ->(_job) { raise Down::ConnectionError, "reset" }) do
      RunScheduledJob.perform_now(job)
    end

    assert_equal Job::FAILED, job.reload.status
  end

  test "marks the job failed when the action returns without output" do
    job = Job.create!(gen_id: SecureRandom.uuid, action_name: "generate_scene_video",
                      class_name: "ReelGenerator::VideoService", params_sent: {}, status: Job::PENDING)

    ReelGenerator::VideoService.stub(:generate_scene_video, ->(_job) { nil }) do
      RunScheduledJob.perform_now(job)
    end

    assert_equal Job::FAILED, job.reload.status
  end
end

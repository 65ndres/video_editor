require "test_helper"
require "open3"

class CreateStoryVideoOutroTest < ActiveSupport::TestCase
  Service = ReelGenerator::VideoService

  setup do
    @root = Dir.mktmpdir("story-video-test")
    @previous_root = Service.instance_variable_get(:@storage_volume_path)
    Service.instance_variable_set(:@storage_volume_path, "#{@root}/")
    @story_id = 9001
    [ 1, 2 ].each { |n| write_clip("#{@root}/story-#{@story_id}/scene-#{n}/merged_audio_video/output.mp4", 1.5) }
  end

  teardown do
    Service.instance_variable_set(:@storage_volume_path, @previous_root)
    FileUtils.rm_rf(@root)
  end

  test "appends the story type's outro after the scenes" do
    outro = "#{@root}/uploaded_outro.mp4"
    write_clip(outro, 1.0, audio: false) # uploads may have no audio track

    job = run_story_job("outro_video_url" => outro)

    assert_equal 1, job.status
    assert_in_delta 4.0, duration(job.file_path), 0.15
    assert audio?(job.file_path)
  end

  test "builds the story without an outro when none is sent" do
    job = run_story_job({})

    assert_equal 1, job.status
    assert_in_delta 3.0, duration(job.file_path), 0.15
  end

  test "still builds the story when the outro can't be used" do
    job = run_story_job("outro_video_url" => "#{@root}/missing.mp4")

    assert_equal 1, job.status
    assert_in_delta 3.0, duration(job.file_path), 0.15
  end

  private

  def run_story_job(extra)
    job = Job.create!(gen_id: SecureRandom.uuid, action_name: "create_story_video",
                      class_name: "ReelGenerator::VideoService",
                      params_sent: { "story_id" => @story_id }.merge(extra))
    Service.create_story_video(job)
    job.reload
  end

  def write_clip(path, seconds, audio: true)
    FileUtils.mkdir_p(File.dirname(path))
    cmd = [ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc=s=64x96:r=30:d=#{seconds}" ]
    cmd += [ "-f", "lavfi", "-i", "sine=f=440:d=#{seconds}", "-c:a", "aac" ] if audio
    cmd += [ "-pix_fmt", "yuv420p", path ]
    assert system(*cmd), "ffmpeg could not write #{path}"
  end

  def duration(path)
    Open3.capture2("ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path).first.to_f
  end

  def audio?(path)
    Open3.capture2("ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", path).first.strip.present?
  end
end

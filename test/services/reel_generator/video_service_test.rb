require "test_helper"
require "minitest/mock"

class ReelGenerator::VideoServiceTest < ActiveSupport::TestCase
  setup do
    @previous_output_media_path = ENV["OUTPUT_MEDIA_PATH"]
    @tmp = Dir.mktmpdir
    ENV["OUTPUT_MEDIA_PATH"] = @tmp
    ReelGenerator::VideoService.instance_variable_set(:@storage_volume_path, nil)
  end

  teardown do
    ENV["OUTPUT_MEDIA_PATH"] = @previous_output_media_path
    ReelGenerator::VideoService.instance_variable_set(:@storage_volume_path, nil)
    FileUtils.remove_entry(@tmp) if @tmp && File.directory?(@tmp)
  end

  test "persist_scene_media overwrites an existing video when given a new remote url" do
    dest = File.join(@tmp, "story-99", "scene-1690", "video", "output.mp4")
    FileUtils.mkdir_p(File.dirname(dest))
    File.binwrite(dest, "OLD_VIDEO")

    Down.stub(:download, ->(_url, destination:, **_) { File.binwrite(destination, "NEW_VIDEO") }) do
      result = ReelGenerator::VideoService.persist_scene_media(
        story_id: 99,
        scene_id: 1690,
        video_url: "https://cdn.example.com/new.mp4"
      )
      assert_equal File.expand_path(dest), result["video_path"]
    end

    assert_equal "NEW_VIDEO", File.binread(dest)
  end

  test "persist_scene_media keeps a local file when source is already on disk" do
    dest = File.join(@tmp, "story-99", "scene-1690", "video", "output.mp4")
    FileUtils.mkdir_p(File.dirname(dest))
    File.binwrite(dest, "LOCAL_VIDEO")

    downloaded = false
    Down.stub(:download, ->(*) { downloaded = true }) do
      result = ReelGenerator::VideoService.persist_scene_media(
        story_id: 99,
        scene_id: 1690,
        video_url: dest
      )
      assert_equal File.expand_path(dest), result["video_path"]
    end

    assert_not downloaded
    assert_equal "LOCAL_VIDEO", File.binread(dest)
  end

  test "fill_output_size is only set when a story type opts in" do
    svc = ReelGenerator::VideoService
    assert_nil svc.fill_output_size({ "output_width" => 1080, "output_height" => 1920 })
    assert_equal [ 1080, 1920 ], svc.fill_output_size({ "fill_output" => true, "output_width" => 1080, "output_height" => 1920 })
    assert_equal [ 1080, 1920 ], svc.fill_output_size({ "fill_output" => "true", "output_width" => "1081", "output_height" => "1920" })
    assert_nil svc.fill_output_size({ "fill_output" => true })
  end

  test "captions centre on caption_center_y and keep the right margin clear" do
    skip "ffmpeg has no subtitles filter" unless ReelGenerator::VideoService.subtitles_supported?

    audio = File.join(@tmp, "a.mp3")
    system(ReelGenerator::VideoService.ffmpeg_bin, "-v", "error", "-f", "lavfi", "-i", "sine=d=2", audio)
    path = File.join(@tmp, "c.ass")

    ReelGenerator::VideoService.send(:write_captions, path, "one two three four", nil, audio,
                                     size: [ 1080, 1920 ], center_y: 1325, margin_right: 140)
    ass = File.read(path)

    assert_includes ass, "PlayResX: 1080"
    assert_match(/Style: Default,.*,5,86,140,\d+,1/, ass)
    assert_includes ass, "{\\pos(513,1325)}one two three"
  end

  test "karaoke scenes render the narration over the verse card" do
    skip "ffmpeg has no subtitles filter" unless ReelGenerator::VideoService.subtitles_supported?

    audio = File.join(@tmp, "a.mp3")
    system(ReelGenerator::VideoService.ffmpeg_bin, "-v", "error", "-f", "lavfi", "-i", "sine=d=1", audio)
    output = File.join(@tmp, "out.mp4")

    ok = ReelGenerator::VideoService.send(:write_karaoke_scene, output, audio, @tmp,
                                          text: "Come to me", word_timings: nil, size: [ 216, 384 ])

    assert ok
    assert_in_delta 1.4, ReelGenerator::VideoService.send(:probe_stream_duration, output), 0.15
    assert_equal [ 216, 384 ], ReelGenerator::VideoService.send(:probe_video_size, output)
    assert_includes File.read(File.join(@tmp, "captions.ass")), "Come"
  end

  test "karaoke merges need no source video" do
    skip "ffmpeg has no subtitles filter" unless ReelGenerator::VideoService.subtitles_supported?

    audio = File.join(@tmp, "a.mp3")
    system(ReelGenerator::VideoService.ffmpeg_bin, "-v", "error", "-f", "lavfi", "-i", "sine=d=1", audio)
    job = Job.create!(action_name: "merge_audio_video", class_name: "ReelGenerator::VideoService", gen_id: SecureRandom.uuid,
                      params_sent: { "story_id" => 1, "scene_id" => 2, "audio_url" => audio, "scene_text" => "Come to me",
                                     "karaoke" => true, "fill_output" => true, "output_width" => 216, "output_height" => 384 })

    ReelGenerator::VideoService.merge_audio_video(job)

    assert_equal 1, job.reload.status
    assert File.exist?(File.join(@tmp, "story-1/scene-2/merged_audio_video/output.mp4"))
  end
end

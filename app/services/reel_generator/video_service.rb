require "base64"
require "fileutils"

class ReelGenerator::VideoService
  FPS = 30
  # Silence kept after each scene's narration so sentences don't run together.
  NARRATION_TAIL_SECONDS = 0.4
  # Crossfade between scenes in the final story video.
  SCENE_CROSSFADE_SECONDS = 0.6
  DEFAULT_OUTPUT_SIZE = [ 1920, 1080 ].freeze
  # x264 settings for every encode. Each scene is encoded more than once
  # (still, scene with audio, final story), and TikTok/Instagram compress the
  # upload again, so the extra bitrate keeps detail in the paper textures.
  ENCODER_PRESET = "medium"
  ENCODER_CRF = "18"
  # Edge brightness (0-255, inverted) below which a uniform border counts as a
  # white frame, and the smallest border worth trimming.
  WHITE_BORDER_LIMIT = 24
  MIN_BORDER_PX = 6
  # Network errors (S3 / CDN resets) are retried this many times in total.
  FETCH_ATTEMPTS = 3
  # Captions show a few words at a time, timed across the narration.
  CAPTION_WORDS_PER_LINE = 3
  # Captions-only scenes use the Promesas verse card art (the background and
  # dove logo serenity-api's verse of the day images use). Light film grain
  # keeps the upscaled gradient from banding.
  KARAOKE_BACKGROUND = Rails.root.join("app/assets/images/karaoke/background.jpg").to_s
  KARAOKE_LOGO = Rails.root.join("app/assets/images/karaoke/logo.png").to_s
  # Brand fonts (Avenir Next) for captions, when present. Not in git: copy the
  # font files here on each machine; without them libass falls back to a
  # system font.
  FONTS_DIR = ENV.fetch("CAPTION_FONTS_DIR", Rails.root.join("storage/fonts").to_s)
  # Homebrew's default ffmpeg has no libass, so captions need ffmpeg-full there.
  FFMPEG_FULL_BIN = "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"

  # Opt-in render settings a story type can send (all absent = legacy behavior):
  #   "fill_output" => true   every clip is scaled and cropped to exactly
  #                            output_width x output_height (no black bars)
  #   "caption_center_y"      caption line centre, in output pixels from the top
  #   "caption_margin_right"  pixels kept free of captions on the right edge
  def self.fill_output_size(params)
    return unless ActiveModel::Type::Boolean.new.cast(params["fill_output"])

    width  = params["output_width"].to_i
    height = params["output_height"].to_i
    return unless width.positive? && height.positive?

    [ width - width % 2, height - height % 2 ]
  end

  def self.ffmpeg_bin
    @ffmpeg_bin ||= ENV["FFMPEG_BIN"].presence || (File.executable?(FFMPEG_FULL_BIN) ? FFMPEG_FULL_BIN : "ffmpeg")
  end

  def self.subtitles_supported?
    return @subtitles_supported if defined?(@subtitles_supported)

    filters = IO.popen([ ffmpeg_bin, "-hide_banner", "-filters" ], err: File::NULL, &:read).to_s
    @subtitles_supported = filters.match?(/^\s*\S+\s+subtitles\s/)
  end
  # Local default: project root (story-{id}/...). Override with OUTPUT_MEDIA_PATH (e.g. Docker: /var/lib/output_media/).
  def self.storage_volume_path
    @storage_volume_path ||= begin
      base = ENV["OUTPUT_MEDIA_PATH"].presence || Rails.root.to_s
      base.end_with?("/") ? base : "#{base}/"
    end
  end

  def self.story_folder_for(story_id)
    "#{storage_volume_path}story-#{story_id}"
  end

  def self.story_video_folder_for(story_id)
    "#{story_folder_for(story_id)}/video"
  end

  def self.ensure_story_layout!(story_id)
    FileUtils.mkdir_p(story_folder_for(story_id))
    FileUtils.mkdir_p(story_video_folder_for(story_id))
  end

  def self.generate_scene_video(job)
    params      = job.params_sent
    story_id    = params["story_id"]
    scene_id    = params["scene_id"]
    audio_url   = params["audio_url"]
    images_urls = params["images_urls"]
    video_name  = "output.mp4"

    ensure_story_layout!(story_id)
    story_folder        = story_folder_for(story_id)
    scene_folder        = "#{story_folder}/scene-#{scene_id}"
    audio_folder        = "#{scene_folder}/audio"
    audio_x_path        = "#{audio_folder}/audio.mp3"
    scene_images_folder = "#{scene_folder}/images"
    scene_video_folder  = "#{scene_folder}/video"
    merged_audio_video_folder = "#{scene_folder}/merged_audio_video"

    FileUtils.mkdir_p(scene_folder)
    FileUtils.mkdir_p(scene_images_folder)
    FileUtils.mkdir_p(scene_video_folder)
    FileUtils.mkdir_p(audio_folder)
    FileUtils.mkdir_p(merged_audio_video_folder)

    audio_x_path = fetch_media(audio_url, audio_x_path)
    unless audio_x_path
      Rails.logger.error("generate_scene_video audio download failed job=#{job.id} scene=#{scene_id} url=#{audio_url}")
      return
    end

    audio_length = probe_stream_duration(audio_x_path)
    audio_length = 3.0 unless audio_length.positive?
    scene_length = audio_length + NARRATION_TAIL_SECONDS
    Rails.logger.info("generate_scene_video audio_length=#{audio_length} scene=#{scene_id}")

    images_urls = Array.wrap(images_urls).map(&:presence).compact
    if images_urls.blank?
      Rails.logger.error("generate_scene_video no images job=#{job.id} scene=#{scene_id}")
      return
    end

    output_mp4  = File.expand_path("#{scene_video_folder}/#{video_name}")
    segments    = []
    per_image   = scene_length / images_urls.length
    output_size = nil

    images_urls.each_with_index do |url, i|
      image_x_path = fetch_media(url, File.expand_path("#{scene_images_folder}/image#{format('%03d', i + 1)}.jpg"))
      unless image_x_path
        Rails.logger.error("generate_scene_video image download failed job=#{job.id} scene=#{scene_id} url=#{url}")
        return
      end

      # With fill_output the still is drawn straight at the output size, so a
      # large (e.g. 2K) image is scaled down once. Otherwise the video keeps the
      # generated images' own size and orientation; the requested size is only
      # a fallback when the image can't be probed.
      output_size ||= fill_output_size(params) || even_size(probe_video_size(image_x_path)) || requested_output_size(params)

      segment = File.expand_path("#{scene_video_folder}/segment#{format('%03d', i)}.mp4")
      unless write_still(image_x_path, segment, per_image, output_size)
        Rails.logger.error("generate_scene_video still failed job=#{job.id} scene=#{scene_id}")
        return
      end
      segments << segment
    end

    concat_ok = write_atomically(output_mp4) do |tmp_path|
      if segments.one?
        FileUtils.cp(segments.first, tmp_path)
        true
      else
        input_txt = File.expand_path("#{scene_images_folder}/input.txt")
        File.write(input_txt, segments.map { |path| "file '#{path}'\n" }.join)
        system(ffmpeg_bin, "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", input_txt, "-c", "copy", tmp_path)
      end
    end

    unless concat_ok && File.exist?(output_mp4)
      Rails.logger.error("generate_scene_video concat failed job=#{job.id} scene=#{scene_id}")
      return
    end

    job.update("status": 1, "file_path": output_mp4)
  end


  def self.merge_audio_video(job)
    params       = job.params_sent
    story_id     = params["story_id"]
    audio_url    = params["audio_url"]
    scene_id     = params["scene_id"]
    video_url    = params["video_url"]
    scene_text   = params["scene_text"]
    audio_name   = "audio.mp3"

    story_folder              = story_folder_for(story_id)
    ensure_story_layout!(story_id)
    scene_folder              = "#{story_folder}/scene-#{scene_id}"
    audio_folder              = "#{scene_folder}/audio"
    merged_audio_video_folder = "#{scene_folder}/merged_audio_video"
    source_video_name         = "source_video.mp4"
    video_x_path              = "#{merged_audio_video_folder}/#{source_video_name}"
    audio_x_path              = "#{audio_folder}/#{audio_name}"
    output_mp4                = "#{merged_audio_video_folder}/output.mp4"

    FileUtils.mkdir_p(audio_folder)
    FileUtils.mkdir_p(merged_audio_video_folder)
    FileUtils.mkdir_p("#{scene_folder}/video")

    scene_video_path = "#{scene_folder}/video/output.mp4"
    audio_in = fetch_media(audio_url, audio_x_path)

    # Captions-only story types have no picture of their own: the scene is the
    # narration over a brand background with karaoke captions.
    if karaoke?(params)
      return merge_karaoke_scene(job, params, audio_in, merged_audio_video_folder, output_mp4)
    end

    video_in = fetch_media(video_url, scene_video_path) || fetch_media(video_url, video_x_path)

    if audio_in.blank? || video_in.blank?
      Rails.logger.error(
        "merge_audio_video media missing job=#{job.id} scene=#{scene_id} " \
        "audio_url=#{audio_url} video_url=#{video_url} audio=#{audio_in} video=#{video_in}"
      )
      return
    end

    output_in = File.expand_path(output_mp4)

    # Absolute paths + no `cd`: after `cd` into merged folder, project-relative `-i` paths break.
    # Pad audio to the video length so concat does not start the next scene's
    # narration while this scene is still on screen.
    fill_size = fill_output_size(params)
    captions = write_captions(
      File.expand_path("#{merged_audio_video_folder}/captions.ass"), scene_text, video_in, audio_in,
      size: fill_size,
      center_y: params["caption_center_y"].presence&.to_i,
      margin_right: params["caption_margin_right"].presence&.to_i
    )
    success  = write_scene_av(output_in, video_in, audio_in, captions_path: captions, fill_size: fill_size)

    unless success && File.exist?(output_in)
      Rails.logger.error("merge_audio_video ffmpeg failed job=#{job.id} scene=#{scene_id}")
      return
    end

    job.update("status": 1, "file_path": output_mp4)
  end


  def self.create_story_video(job)
    params             = job.params_sent
    story_id           = params["story_id"]
    story_folder       = story_folder_for(story_id)
    story_video_folder = story_video_folder_for(story_id)

    unless File.directory?(story_folder)
      Rails.logger.error("create_story_video missing story folder story=#{story_id} path=#{story_folder}")
      return
    end

    # Sort numerically: "scene-10" must come after "scene-9".
    story_scenes_folders = Dir.children(story_folder).grep(/\Ascene-\d+\z/).sort_by { |name| name[/\d+/].to_i }

    merged_videos = story_scenes_folders.filter_map do |scene_folder|
      path = File.join(story_folder, scene_folder, "merged_audio_video", "output.mp4")
      path if File.exist?(path)
    end

    if merged_videos.empty?
      Rails.logger.error("create_story_video no merged scene videos story=#{story_id} path=#{story_folder}")
      return
    end

    ensure_story_layout!(story_id)

    # The story type's outro (e.g. "The Gospel of the Lord" + app CTA) plays last,
    # joined with the same crossfade as the scenes. A missing outro never blocks the story.
    outro = fetch_outro(story_id, params["outro_video_url"])
    merged_videos << outro if outro
    output_mp4 = File.join(story_video_folder, "output.mp4")

    unless write_crossfaded_story(output_mp4, merged_videos, fill_size: fill_output_size(params))
      Rails.logger.error("create_story_video ffmpeg failed story=#{story_id}")
      return
    end

    job.update("status": 1, "file_path": output_mp4)
  end


  def self.folder_generator
  end

  def self.karaoke?(params)
    ActiveModel::Type::Boolean.new.cast(params["karaoke"])
  end

  def self.merge_karaoke_scene(job, params, audio_path, folder, output_mp4)
    scene_id = params["scene_id"]
    if audio_path.blank?
      Rails.logger.error("merge_audio_video karaoke audio missing job=#{job.id} scene=#{scene_id} audio_url=#{params['audio_url']}")
      return
    end

    size = fill_output_size(params) || requested_output_size(params)
    output_path = File.expand_path(output_mp4)
    ok = write_karaoke_scene(
      output_path, audio_path, File.expand_path(folder),
      text: params["scene_text"], word_timings: params["word_timings"], size: size,
      center_y: params["karaoke_center_y"].presence&.to_i,
      heading: params["karaoke_heading"], reference: params["karaoke_reference"]
    )
    unless ok && File.exist?(output_path)
      Rails.logger.error("merge_audio_video karaoke ffmpeg failed job=#{job.id} scene=#{scene_id}")
      return
    end

    job.update("status": 1, "file_path": output_mp4)
  end
  private_class_method :merge_karaoke_scene

  # The narration over the verse card, with every word on screen and each
  # one filling in as it is spoken (see KaraokeCaptions).
  def self.write_karaoke_scene(output_path, audio_path, folder, text:, word_timings:, size:, center_y: nil, heading: nil, reference: nil)
    audio_duration = probe_stream_duration(audio_path)
    return false unless audio_duration.positive?

    duration = audio_duration + NARRATION_TAIL_SECONDS
    layout = ReelGenerator::KaraokeCaptions.layout(size, center_y: center_y)
    background = write_karaoke_background("#{folder}/background.mp4", duration, size, layout)
    return false unless background

    unless subtitles_supported?
      Rails.logger.error("karaoke scene needs the subtitles filter: #{ffmpeg_bin} has none (install ffmpeg-full or set FFMPEG_BIN)")
      return false
    end

    words = ReelGenerator::KaraokeCaptions.words_for(text, word_timings, audio_duration)
    captions = ReelGenerator::KaraokeCaptions.write(
      "#{folder}/captions.ass", words, duration: duration, size: size, center_y: center_y,
      heading: heading, reference: reference
    )
    write_scene_av(output_path, background, audio_path, captions_path: captions, fill_size: size)
  end

  # The background art scaled to cover the frame (cropping the sides, as the
  # serenity TikTok image does) with the logo centred under the card.
  def self.write_karaoke_background(output_path, duration, size, layout)
    width, height = size
    frames = [ (duration * FPS).ceil, 1 ].max
    logo_height = layout.logo.height

    ok = write_atomically(output_path) do |tmp_path|
      system(
        ffmpeg_bin, "-y", "-v", "error",
        "-loop", "1", "-framerate", FPS.to_s, "-i", KARAOKE_BACKGROUND,
        "-i", KARAOKE_LOGO,
        "-filter_complex",
        "[0:v]scale=#{width}:#{height}:force_original_aspect_ratio=increase,crop=#{width}:#{height},noise=alls=4:allf=t[bg];" \
        "[1:v]scale=-2:#{logo_height}[logo];" \
        "[bg][logo]overlay=x=(main_w-overlay_w)/2:y=#{layout.logo.y},setsar=1,format=yuv420p[v]",
        "-map", "[v]",
        "-frames:v", frames.to_s,
        "-c:v", "libx264", "-preset", ENCODER_PRESET, "-crf", ENCODER_CRF,
        "-movflags", "+faststart",
        tmp_path
      )
    end
    output_path if ok
  end
  private_class_method :write_karaoke_background

  # Downloads the outro next to the story and makes sure it has an audio track
  # (the crossfade joins audio too). Returns its path, or nil to skip the outro.
  def self.fetch_outro(story_id, outro_url)
    return if outro_url.blank?

    outro_folder = "#{story_folder_for(story_id)}/outro"
    FileUtils.mkdir_p(outro_folder)
    source = fetch_media(outro_url, "#{outro_folder}/source.mp4")
    unless source && probe_stream_duration(source, "v:0").positive?
      Rails.logger.error("create_story_video outro unusable story=#{story_id} url=#{outro_url}")
      return
    end
    return source if audio_stream?(source)

    with_audio = "#{outro_folder}/with_audio.mp4"
    ok = write_atomically(with_audio) do |tmp_path|
      system(
        ffmpeg_bin, "-y", "-v", "error",
        "-i", source, "-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo",
        "-map", "0:v:0", "-map", "1:a", "-shortest",
        "-c:v", "copy", "-c:a", "aac", "-b:a", "192k",
        tmp_path
      )
    end
    return with_audio if ok

    Rails.logger.error("create_story_video outro silent track failed story=#{story_id}")
    nil
  end
  private_class_method :fetch_outro

  def self.audio_stream?(path)
    raw = IO.popen(
      [ "ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", path ],
      err: File::NULL,
      &:read
    )
    raw.to_s.strip.present?
  end
  private_class_method :audio_stream?

  def self.persist_scene_media(story_id:, scene_id:, audio_url: nil, video_url: nil, audio_base64: nil)
    ensure_story_layout!(story_id)
    scene_folder = "#{story_folder_for(story_id)}/scene-#{scene_id}"
    audio_path   = "#{scene_folder}/audio/audio.mp3"
    video_path   = "#{scene_folder}/video/output.mp4"

    FileUtils.mkdir_p(File.dirname(audio_path))
    FileUtils.mkdir_p(File.dirname(video_path))

    saved_audio = write_audio_bytes(audio_path, audio_base64) ||
      (audio_url.present? ? fetch_media(audio_url, audio_path) : nil) ||
      (File.exist?(audio_path) ? File.expand_path(audio_path) : nil)
    saved_video = video_url.present? ? fetch_media(video_url, video_path) : (File.exist?(video_path) ? File.expand_path(video_path) : nil)

    { "audio_path" => saved_audio, "video_path" => saved_video }
  end

  def self.write_audio_bytes(audio_path, audio_base64)
    return if audio_base64.blank?

    File.binwrite(audio_path, Base64.decode64(audio_base64))
    File.expand_path(audio_path) if File.exist?(audio_path) && File.size(audio_path).positive?
  rescue ArgumentError => e
    Rails.logger.error("write_audio_bytes failed dest=#{audio_path} error=#{e.class}: #{e.message}")
    nil
  end
  private_class_method :write_audio_bytes

  def self.fetch_media(source, download_path)
    source = source.to_s
    dest = download_path.to_s
    remote = source.match?(/\Ahttps?:\/\//i)

    unless remote
      return File.expand_path(dest) if File.exist?(dest)
      return File.expand_path(source) if source.present? && File.exist?(source)
      return
    end

    # Always re-download remote URLs. Scene regeneration writes to the same
    # output.mp4 path, so keeping an existing dest would stitch the old clip.
    attempts = 0
    begin
      attempts += 1
      Down.download(
        source,
        destination: download_path,
        headers: { "User-Agent" => "video-editor" }
      )
    rescue Down::ConnectionError, Down::SSLError, Down::TimeoutError, Down::ServerError => e
      raise if attempts >= FETCH_ATTEMPTS

      Rails.logger.warn("fetch_media retry #{attempts}/#{FETCH_ATTEMPTS} source=#{source} error=#{e.class}: #{e.message}")
      sleep(2 * attempts)
      retry
    end
    File.expand_path(download_path) if File.exist?(download_path)
  rescue Down::Error => e
    Rails.logger.error("fetch_media failed source=#{source} dest=#{download_path} error=#{e.class}: #{e.message}")
    nil
  end
  private_class_method :fetch_media

  def self.requested_output_size(params)
    width  = params["output_width"].to_i
    height = params["output_height"].to_i
    return DEFAULT_OUTPUT_SIZE.dup unless width.positive? && height.positive?

    [ width - width % 2, height - height % 2 ]
  end
  private_class_method :requested_output_size

  def self.even_size(size)
    return unless size

    width, height = size
    [ width - width % 2, height - height % 2 ]
  end
  private_class_method :even_size

  # Some generated images come wrapped in a white margin/panel frame. Returns
  # an ffmpeg crop filter that removes it, or nil when the image is full-bleed.
  def self.white_border_crop(image_path)
    log = IO.popen(
      [ ffmpeg_bin, "-v", "info", "-i", image_path,
        "-vf", "negate,cropdetect=limit=#{WHITE_BORDER_LIMIT}:round=2:skip=0:reset=0",
        "-frames:v", "1", "-f", "null", "-" ],
      err: [ :child, :out ],
      &:read
    )
    w, h, x, y = log.to_s.scan(/crop=(\d+):(\d+):(\d+):(\d+)/).last&.map(&:to_i)
    image_w, image_h = probe_video_size(image_path)
    return unless w && image_w && w.positive? && h.positive?

    borders = [ x, y, image_w - w - x, image_h - h - y ]
    return if borders.max < MIN_BORDER_PX

    "crop=#{w}:#{h}:#{x}:#{y}"
  end
  private_class_method :white_border_crop

  # Holds the image still (no zoom or pan) for the whole duration, filling
  # the output size.
  def self.write_still(image_path, output_path, duration, output_size)
    width, height = output_size
    frames = [ (duration * FPS).round, 1 ].max

    filter = [
      white_border_crop(image_path),
      "scale=#{width}:#{height}:force_original_aspect_ratio=increase:flags=lanczos",
      "crop=#{width}:#{height}",
      "setsar=1",
      "format=yuv420p"
    ].compact.join(",")

    write_atomically(output_path) do |tmp_path|
      system(
        ffmpeg_bin, "-y", "-v", "error",
        "-loop", "1", "-framerate", FPS.to_s,
        "-i", image_path,
        "-vf", filter,
        "-frames:v", frames.to_s,
        "-c:v", "libx264", "-preset", ENCODER_PRESET, "-crf", ENCODER_CRF, "-tune", "stillimage",
        "-movflags", "+faststart",
        tmp_path
      )
    end
  end
  private_class_method :write_still

  # ffmpeg writes to a unique temp file next to `path`, which is renamed into
  # place only on success. Two jobs for the same scene (duplicate requests)
  # would otherwise write one output.mp4 at once and interleave into a
  # corrupt file; this way the last one to finish wins with a whole file.
  def self.write_atomically(path)
    tmp_path = File.join(File.dirname(path), ".#{File.basename(path, '.*')}-#{SecureRandom.hex(6)}#{File.extname(path)}")
    ok = yield(tmp_path) && File.exist?(tmp_path)
    File.rename(tmp_path, path) if ok
    !!ok
  ensure
    FileUtils.rm_f(tmp_path) if tmp_path
  end
  private_class_method :write_atomically

  # The scene lasts as long as its narration (plus a short breath). If the
  # visual is shorter, hold its last frame; if it is longer (fixed-length AI
  # clips), cut it so no scene ends in silence. The voice is never cut.
  def self.write_scene_av(output_path, video_path, audio_path, captions_path: nil, fill_size: nil)
    video_duration = probe_stream_duration(video_path, "v:0")
    audio_duration = probe_stream_duration(audio_path)
    return false unless video_duration.positive? && audio_duration.positive?

    target = audio_duration + NARRATION_TAIL_SECONDS
    hold   = [ target - video_duration, 0 ].max
    target_s = format("%.3f", target)

    write_atomically(output_path) do |tmp_path|
      system(
        ffmpeg_bin, "-y", "-v", "error",
        "-i", video_path, "-i", audio_path,
        "-filter_complex",
        "[0:v]fps=#{FPS},#{fill_filter(fill_size)}tpad=stop_mode=clone:stop_duration=#{format('%.3f', hold)}#{captions_filter(captions_path)},setsar=1,format=yuv420p[v];" \
        "[1:a]aresample=44100,aformat=channel_layouts=stereo,apad[a]",
        "-map", "[v]", "-map", "[a]",
        "-t", target_s,
        "-c:v", "libx264", "-preset", ENCODER_PRESET, "-crf", ENCODER_CRF,
        "-c:a", "aac", "-b:a", "192k",
        "-movflags", "+faststart",
        tmp_path
      )
    end
  end
  private_class_method :write_scene_av

  # Writes an ASS caption file for the scene narration: a few words at a time,
  # each shown for a share of the narration proportional to its length.
  # Returns nil when there is nothing to caption or ffmpeg can't burn subtitles.
  def self.write_captions(path, text, video_path, audio_path, size: nil, center_y: nil, margin_right: nil)
    words = text.to_s.split
    return if words.empty?

    unless subtitles_supported?
      Rails.logger.warn("captions skipped: #{ffmpeg_bin} has no subtitles filter (install ffmpeg-full or set FFMPEG_BIN)")
      return
    end

    duration = probe_stream_duration(audio_path)
    width, height = size || probe_video_size(video_path)
    return unless duration.positive? && width && height

    # Default: bottom-centred, 18% up. With center_y each line is centred on
    # that height, inside the margins (the right one clears Reels' buttons).
    margin_l = (width * 0.08).round
    margin_r = [ margin_right.to_i, margin_l ].max
    position = ""
    alignment = 2
    if center_y.to_i.positive?
      alignment = 5
      position  = "{\\pos(#{((margin_l + width - margin_r) / 2.0).round},#{center_y.to_i})}"
    end

    lines  = words.each_slice(CAPTION_WORDS_PER_LINE).map { |slice| slice.join(" ") }
    total  = lines.sum { |line| line.length + 1 }.to_f
    start  = 0.0
    events = lines.map do |line|
      finish = start + duration * (line.length + 1) / total
      event  = "Dialogue: 0,#{ass_time(start)},#{ass_time(finish)},Default,,0,0,0,,#{position}#{ass_escape(line)}"
      start  = finish
      event
    end

    font_size = (height * 0.05).round
    File.write(path, <<~ASS)
      [Script Info]
      ScriptType: v4.00+
      PlayResX: #{width}
      PlayResY: #{height}
      WrapStyle: 0

      [V4+ Styles]
      Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
      Style: Default,Arial,#{font_size},&H00FFFFFF,&H00FFFFFF,&H00000000,&H64000000,-1,0,0,0,100,100,0,0,1,#{(font_size * 0.08).round(1)},#{(font_size * 0.04).round(1)},#{alignment},#{margin_l},#{margin_r},#{(height * 0.18).round},1

      [Events]
      Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
      #{events.join("\n")}
    ASS
    path
  end
  private_class_method :write_captions

  # Scales the picture to cover the size and crops the overflow, so it fills
  # the frame exactly. Empty when no fill size was requested.
  def self.fill_filter(fill_size)
    return "" unless fill_size

    width, height = fill_size
    "scale=#{width}:#{height}:force_original_aspect_ratio=increase:flags=lanczos,crop=#{width}:#{height},"
  end
  private_class_method :fill_filter

  def self.captions_filter(captions_path)
    return "" if captions_path.blank?

    fonts = File.directory?(FONTS_DIR) ? ":fontsdir='#{FONTS_DIR}'" : ""
    ",subtitles=filename='#{captions_path}'#{fonts}"
  end
  private_class_method :captions_filter

  def self.ass_time(seconds)
    centis = (seconds * 100).round
    format("%d:%02d:%02d.%02d", centis / 360_000, (centis / 6000) % 60, (centis / 100) % 60, centis % 100)
  end
  private_class_method :ass_time

  def self.ass_escape(text)
    text.gsub("\\", "\\\\").gsub("{", "\\{").gsub("}", "\\}")
  end
  private_class_method :ass_escape

  # Joins scene clips with video crossfades. Narration is laid end to end, so
  # every scene keeps its full audio and the picture blends across the pause
  # between sentences. Each clip's picture is padded by half a fade on the end
  # and the fade is centred on the boundary, keeping audio and video in sync.
  def self.write_crossfaded_story(output_path, clips, fill_size: nil)
    durations = clips.map { |clip| probe_stream_duration(clip) }
    return false if durations.any? { |d| !d.positive? }

    width, height = fill_size || probe_video_size(clips.first)
    return false unless width && height

    fade = [ SCENE_CROSSFADE_SECONDS, durations.min / 3.0 ].min
    half = fade / 2.0
    total = durations.sum
    graph = []

    clips.each_index do |i|
      # Legacy: letterbox clips that differ from the first. With a fill size,
      # every clip (outro included) is cropped to fill the frame instead.
      fit = fill_size ? fill_filter(fill_size) : "scale=#{width}:#{height}:force_original_aspect_ratio=decrease," \
                                               "pad=#{width}:#{height}:(ow-iw)/2:(oh-ih)/2,"
      graph << "[#{i}:v]fps=#{FPS},#{fit}setsar=1,format=yuv420p," \
               "tpad=stop_mode=clone:stop_duration=#{format('%.3f', half)},settb=AVTB[v#{i}]"
      graph << "[#{i}:a]aresample=44100,aformat=sample_fmts=fltp:channel_layouts=stereo,apad," \
               "atrim=0:#{format('%.3f', durations[i])},asetpts=PTS-STARTPTS[a#{i}]"
    end

    last_v = "v0"
    elapsed = 0.0
    clips.each_index.drop(1).each do |i|
      elapsed += durations[i - 1]
      out = "x#{i}"
      graph << "[#{last_v}][v#{i}]xfade=transition=fade:duration=#{format('%.3f', fade)}:" \
               "offset=#{format('%.3f', elapsed - half)}[#{out}]"
      last_v = out
    end

    ending = format("%.3f", [ total - 1.0, 0 ].max)
    graph << "[#{last_v}]fade=t=in:st=0:d=0.5,fade=t=out:st=#{ending}:d=1,trim=0:#{format('%.3f', total)}[vout]"
    graph << "#{clips.each_index.map { |i| "[a#{i}]" }.join}concat=n=#{clips.length}:v=0:a=1," \
             "afade=t=out:st=#{ending}:d=1[aout]"

    args = [ "-y", "-v", "error" ]
    clips.each { |clip| args += [ "-i", clip ] }
    args += [
      "-filter_complex", graph.join(";"),
      "-map", "[vout]", "-map", "[aout]",
      "-c:v", "libx264", "-preset", ENCODER_PRESET, "-crf", ENCODER_CRF,
      "-c:a", "aac", "-b:a", "192k",
      "-movflags", "+faststart"
    ]
    write_atomically(output_path) { |tmp_path| system([ ffmpeg_bin, "ffmpeg" ], *args, tmp_path) }
  end
  private_class_method :write_crossfaded_story

  def self.probe_video_size(path)
    raw = IO.popen(
      [ "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", path ],
      err: File::NULL,
      &:read
    )
    width, height = raw.to_s.strip.split(",").map(&:to_i)
    [ width, height ] if width.to_i.positive? && height.to_i.positive?
  end
  private_class_method :probe_video_size

  def self.probe_stream_duration(path, stream_spec = nil)
    cmd = [ "ffprobe", "-v", "error" ]
    cmd += [ "-select_streams", stream_spec ] if stream_spec
    cmd += [ "-show_entries", stream_spec ? "stream=duration" : "format=duration", "-of", "csv=p=0", path ]
    raw = IO.popen(cmd, err: File::NULL, &:read)
    duration = raw.to_f
    return duration if duration.positive?

    raw = IO.popen(
      [ "ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", path ],
      err: File::NULL,
      &:read
    )
    raw.to_f
  end
  private_class_method :probe_stream_duration
end

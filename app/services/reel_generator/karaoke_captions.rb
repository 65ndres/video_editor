# Builds the ASS subtitle file for a captions-only ("karaoke") scene in the
# Promesas verse card style (the same card serenity-api's admin downloads for
# the verse of the day): an italic heading, a frosted box with the narration
# and the reference under it, and the dove logo below (drawn into the
# background by VideoService at #layout's logo rect).
#
# Words not yet spoken are dimmed and each one fills in as the narrator says
# it. Word times come from the narration's character alignment (ElevenLabs
# "with-timestamps"); without one, words are timed by length across the audio.
#
# Every measurement is the serenity TikTok layout (1080x1920), scaled to the
# output height. The box is the same size in every scene, so crossfades only
# change the words.
class ReelGenerator::KaraokeCaptions
  FONT = "Avenir Next Medium"             # body and reference, weight 500
  HEADING_FONT = "Avenir Next Demi Bold"  # heading, italic 600
  DEFAULT_HEADING = "Verse of the day"
  # ASS font sizes measure ascender + descender; Avenir Next's is 1.366 em.
  FONT_HEIGHT_EM = 1.366
  # Medium is a little wider than Regular (CHAR_WIDTHS).
  MEDIUM_WIDTH_FACTOR = 1.04

  # Pixels at 1920 tall (serenity's LAYOUTS.tiktok).
  BASE_HEIGHT = 1920.0
  HEADING_SIZE = 58
  HEADING_LINE_HEIGHT = 72
  HEADING_WIDTH = 0.72
  BOX_WIDTH = 0.74
  BOX_PADDING_X = 80 # both sides together
  BOX_PADDING_TOP = 58
  BOX_PADDING_BOTTOM = 52
  ADDRESS_GAP = 38
  ADDRESS_SIZE = 44
  BODY_SIZE = 66
  MIN_BODY_SIZE = 46
  LINE_HEIGHT = 1.25 # in body font sizes
  # The box always has room for this many lines at BODY_SIZE; longer scenes
  # shrink the text (down to MIN_BODY_SIZE), then turn the page.
  BOX_LINES = 5
  # The box is this much taller than BOX_LINES needs; the extra height goes
  # to the text area (font sizes stay the same, more lines fit a page).
  BOX_HEIGHT_SCALE = 1.3
  LOGO_HEIGHT = 180
  GAP = 70
  RADIUS = 30
  CENTER_Y = 0.46

  SUNG_COLOR = "#FFFFFF"
  UNSUNG_COLOR = "#FFFFFF"
  UNSUNG_OPACITY = 0.42
  BOX_FILL_OPACITY = 0.14
  BOX_STROKE_OPACITY = 0.42
  BOX_STROKE_WIDTH = 1.5
  PAGE_FADE_MS = 150

  # Avenir Next Regular advance widths (em), for wrapping lines to the box.
  CHAR_WIDTHS = {
    " " => 0.25, "!" => 0.328, "\"" => 0.405, "'" => 0.26, "(" => 0.3, ")" => 0.3, "," => 0.26,
    "-" => 0.32, "." => 0.26, ":" => 0.3, ";" => 0.3, "?" => 0.482, "’" => 0.222, "‘" => 0.222,
    "“" => 0.387, "”" => 0.387, "—" => 0.6, "–" => 0.4, "…" => 1.0, "¡" => 0.328, "¿" => 0.482,
    "A" => 0.7, "B" => 0.636, "C" => 0.72, "D" => 0.757, "E" => 0.592, "F" => 0.562, "G" => 0.779,
    "H" => 0.718, "I" => 0.26, "J" => 0.492, "K" => 0.628, "L" => 0.51, "M" => 0.886, "N" => 0.764,
    "O" => 0.85, "P" => 0.58, "Q" => 0.843, "R" => 0.599, "S" => 0.564, "T" => 0.57, "U" => 0.71,
    "V" => 0.623, "W" => 0.972, "X" => 0.649, "Y" => 0.602, "Z" => 0.572,
    "a" => 0.534, "b" => 0.637, "c" => 0.5, "d" => 0.637, "e" => 0.572, "f" => 0.295, "g" => 0.632,
    "h" => 0.583, "i" => 0.25, "j" => 0.251, "k" => 0.51, "l" => 0.252, "m" => 0.883, "n" => 0.581,
    "o" => 0.611, "p" => 0.635, "q" => 0.635, "r" => 0.36, "s" => 0.444, "t" => 0.317, "u" => 0.581,
    "v" => 0.488, "w" => 0.746, "x" => 0.484, "y" => 0.488, "z" => 0.442
  }.freeze
  DEFAULT_CHAR_WIDTH = 0.58

  Word = Struct.new(:text, :start, :finish)
  Rect = Struct.new(:x, :y, :width, :height)
  Layout = Struct.new(:heading_y, :box, :text_area, :address_y, :logo, :scale)

  # words: [Word], duration: seconds the scene is on screen, size: [w, h].
  def self.write(path, words, duration:, size:, center_y: nil, heading: nil, reference: nil)
    return if words.empty? || !duration.to_f.positive?

    captions = new(words, duration: duration, size: size, center_y: center_y, heading: heading, reference: reference)
    File.write(path, captions.to_ass)
    path
  end

  # Where every piece of the card goes for an output size. Fixed sizes only,
  # so every scene of a story has the same card.
  def self.layout(size, center_y: nil)
    width, height = size
    s = height / BASE_HEIGHT
    box_w = (width * BOX_WIDTH).round
    chrome_h = (BOX_PADDING_TOP + BOX_PADDING_BOTTOM + ADDRESS_GAP + ADDRESS_SIZE) * s
    box_h = ((chrome_h + BOX_LINES * BODY_SIZE * LINE_HEIGHT * s) * BOX_HEIGHT_SCALE).round
    text_h = box_h - chrome_h
    logo_h = (LOGO_HEIGHT * s).round
    gap = GAP * s
    group_h = HEADING_LINE_HEIGHT * s + gap + box_h + gap + logo_h
    center = center_y.to_i.positive? ? center_y.to_i : height * CENTER_Y
    top = [ center - group_h / 2.0, 0 ].max

    box_y = (top + HEADING_LINE_HEIGHT * s + gap).round
    box = Rect.new(((width - box_w) / 2.0).round, box_y, box_w, box_h)
    text_area = Rect.new(box.x + (BOX_PADDING_X * s / 2).round, (box_y + BOX_PADDING_TOP * s).round,
                         box_w - (BOX_PADDING_X * s).round, text_h.round)
    Layout.new(
      (top + HEADING_LINE_HEIGHT * s / 2).round,
      box,
      text_area,
      (text_area.y + text_area.height + (ADDRESS_GAP + ADDRESS_SIZE / 2.0) * s).round,
      Rect.new(nil, (box_y + box_h + gap).round, nil, logo_h),
      s
    )
  end

  # Words with times from a character alignment, matched to the scene text.
  # Falls back to length-proportional timing when the alignment is missing or
  # does not spell the same words.
  def self.words_for(text, alignment, audio_duration)
    spoken = text.to_s.split
    return [] if spoken.empty?

    timed = aligned_words(alignment)
    if timed && timed.map(&:text) == spoken
      timed
    elsif timed && timed.size == spoken.size
      timed.each_with_index.map { |word, i| Word.new(spoken[i], word.start, word.finish) }
    else
      proportional_words(spoken, audio_duration)
    end
  end

  # Width of text in Avenir Next Medium at font_size pixels.
  def self.text_width(text, font_size)
    text.to_s.each_char.sum { |char| CHAR_WIDTHS.fetch(char, DEFAULT_CHAR_WIDTH) } * font_size * MEDIUM_WIDTH_FACTOR
  end

  def self.aligned_words(alignment)
    alignment = alignment.to_h.stringify_keys
    chars   = Array(alignment["characters"])
    starts  = Array(alignment["character_start_times_seconds"])
    finishes = Array(alignment["character_end_times_seconds"])
    return if chars.empty? || chars.size != starts.size || chars.size != finishes.size

    words = []
    current = nil
    chars.each_with_index do |char, i|
      if char.to_s.match?(/\A\s*\z/)
        current = nil
        next
      end
      if current
        current.text << char.to_s
        current.finish = finishes[i].to_f
      else
        current = Word.new(+char.to_s, starts[i].to_f, finishes[i].to_f)
        words << current
      end
    end
    words.presence
  end
  private_class_method :aligned_words

  def self.proportional_words(spoken, duration)
    total = spoken.sum { |word| word.length + 1 }.to_f
    clock = 0.0
    spoken.map do |word|
      finish = clock + duration.to_f * (word.length + 1) / total
      timed = Word.new(word, clock, finish)
      clock = finish
      timed
    end
  end
  private_class_method :proportional_words

  def initialize(words, duration:, size:, center_y: nil, heading: nil, reference: nil)
    @words = words
    @duration = duration.to_f
    @width, @height = size
    @layout = self.class.layout(size, center_y: center_y)
    @heading = heading.presence || DEFAULT_HEADING
    @reference = reference.to_s.strip
  end

  def body_size
    fit.first
  end

  def to_ass
    <<~ASS
      [Script Info]
      ScriptType: v4.00+
      PlayResX: #{@width}
      PlayResY: #{@height}
      WrapStyle: 2
      ScaledBorderAndShadow: yes

      [V4+ Styles]
      Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
      Style: Karaoke,#{FONT},#{ass_size(body_size)},#{ass_color(SUNG_COLOR)},#{ass_color(UNSUNG_COLOR, UNSUNG_OPACITY)},&HFF000000,&HFF000000,0,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1
      Style: Heading,#{HEADING_FONT},#{ass_size(HEADING_SIZE * scale)},&H00FFFFFF,&H00FFFFFF,&HFF000000,&HFF000000,-1,-1,0,0,100,100,0,0,1,0,0,5,0,0,0,1
      Style: Address,#{FONT},#{ass_size(ADDRESS_SIZE * scale)},&H00FFFFFF,&H00FFFFFF,&HFF000000,&HFF000000,0,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1
      Style: Card,#{FONT},20,#{ass_color("#FFFFFF", BOX_FILL_OPACITY)},#{ass_color("#FFFFFF", BOX_FILL_OPACITY)},#{ass_color("#FFFFFF", BOX_STROKE_OPACITY)},&HFF000000,0,0,0,0,100,100,0,0,1,#{(BOX_STROKE_WIDTH * scale).round(2)},0,7,0,0,0,1

      [Events]
      Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
      #{events.join("\n")}
    ASS
  end

  private

  def scale
    @layout.scale
  end

  def events
    whole = "#{ass_time(0)},#{ass_time(@duration)}"
    center_x = @width / 2
    static = [
      "Dialogue: 0,#{whole},Card,,0,0,0,,#{card}",
      "Dialogue: 1,#{whole},Heading,,0,0,0,,{\\pos(#{center_x},#{@layout.heading_y})}#{escape(@heading)}"
    ]
    static << "Dialogue: 1,#{whole},Address,,0,0,0,,{\\pos(#{center_x},#{@layout.address_y})}#{escape(@reference)}" if @reference.present?
    static + karaoke_events(center_x)
  end

  # One event per line, each placed exactly (LINE_HEIGHT apart) and centred
  # in the box. Every line of a page appears with the page and starts filling
  # when its first word is spoken.
  def karaoke_events(center_x)
    size, lines = fit
    line_height = size * LINE_HEIGHT
    pages = lines.each_slice(lines_per_page(size)).to_a
    area = @layout.text_area
    pages.each_with_index.flat_map do |page, index|
      start = index.zero? ? 0.0 : page.first.first.start
      finish = index == pages.size - 1 ? @duration : pages[index + 1].first.first.start
      fade = pages.size > 1 ? "\\fad(#{index.zero? ? 0 : PAGE_FADE_MS},#{index == pages.size - 1 ? 0 : PAGE_FADE_MS})" : ""
      top = area.y + (area.height - page.size * line_height) / 2.0
      page.each_with_index.map do |line, line_index|
        y = (top + line_height * (line_index + 0.5)).round
        "Dialogue: 2,#{ass_time(start)},#{ass_time(finish)},Karaoke,,0,0,0,,{\\pos(#{center_x},#{y})#{fade}}#{karaoke_text(line, start)}"
      end
    end
  end

  # The largest body size (BODY_SIZE down to MIN_BODY_SIZE) whose lines fit
  # the box, and those lines.
  def fit
    @fit ||= begin
      size = BODY_SIZE * scale
      lines = wrap(size)
      while lines.size > lines_per_page(size) && size - 2 * scale >= MIN_BODY_SIZE * scale
        size -= 2 * scale
        lines = wrap(size)
      end
      [ size, lines ]
    end
  end

  def lines_per_page(size)
    [ (@layout.text_area.height / (size * LINE_HEIGHT)).floor, 1 ].max
  end

  def wrap(size)
    max_width = @layout.text_area.width
    @words.each_with_object([ [] ]) do |word, result|
      line = result.last
      candidate = (line.map(&:text) + [ word.text ]).join(" ")
      result << (line = []) if line.any? && self.class.text_width(candidate, size) > max_width
      line << word
    end
  end

  # Each word fills ({\kf}) from the moment it is spoken until the next word
  # starts, so the colour flows continuously through the sentence.
  def karaoke_text(line, page_start)
    lead = centis(line.first.start - page_start)
    parts = lead.positive? ? [ "{\\k#{lead}}" ] : []
    line.each_with_index do |word, word_index|
      next_word = line[word_index + 1] || @words[@words.index(line.last) + 1]
      until_next = next_word ? next_word.start : word.finish
      span = [ centis(until_next - word.start), 1 ].max
      separator = word_index == line.size - 1 ? "" : " "
      parts << "{\\kf#{span}}#{escape(word.text)}#{separator}"
    end
    parts.join
  end

  # The frosted box: a rounded rectangle in ASS vector commands, a light
  # white fill with a thin white edge.
  def card
    box = @layout.box
    w, h = box.width, box.height
    r = [ (RADIUS * scale).round, h / 2 ].min
    k = (r * 0.45).round # control point offset for the corner curves
    path = [
      "m #{r} 0", "l #{w - r} 0", "b #{w - k} 0 #{w} #{k} #{w} #{r}",
      "l #{w} #{h - r}", "b #{w} #{h - k} #{w - k} #{h} #{w - r} #{h}",
      "l #{r} #{h}", "b #{k} #{h} 0 #{h - k} 0 #{h - r}",
      "l 0 #{r}", "b 0 #{k} #{k} 0 #{r} 0"
    ].join(" ")
    "{\\pos(#{box.x},#{box.y})\\p1}#{path}{\\p0}"
  end

  # Pixel font size -> ASS font size (which also counts the descender).
  def ass_size(pixels)
    (pixels * FONT_HEIGHT_EM).round
  end

  def centis(seconds)
    (seconds * 100).round
  end

  def ass_time(seconds)
    centis = (seconds * 100).round
    format("%d:%02d:%02d.%02d", centis / 360_000, (centis / 6000) % 60, (centis / 100) % 60, centis % 100)
  end

  # "#RRGGBB" + opacity -> ASS "&HAABBGGRR" (alpha 00 is opaque).
  def ass_color(hex, opacity = 1.0)
    r, g, b = hex.delete("#").scan(/../)
    alpha = ((1.0 - opacity) * 255).round
    format("&H%02X%s%s%s", alpha, b.upcase, g.upcase, r.upcase)
  end

  def escape(text)
    text.gsub("\\", "\\\\").gsub("{", "\\{").gsub("}", "\\}")
  end
end

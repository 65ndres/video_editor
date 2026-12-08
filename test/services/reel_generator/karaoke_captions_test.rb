require "test_helper"

class ReelGenerator::KaraokeCaptionsTest < ActiveSupport::TestCase
  Captions = ReelGenerator::KaraokeCaptions

  def alignment_for(text, seconds_per_char: 0.1)
    chars = text.chars
    {
      "characters" => chars,
      "character_start_times_seconds" => chars.each_index.map { |i| (i * seconds_per_char).round(3) },
      "character_end_times_seconds" => chars.each_index.map { |i| ((i + 1) * seconds_per_char).round(3) }
    }
  end

  test "words take their times from the character alignment" do
    words = Captions.words_for("Come to me,", alignment_for("Come to me,"), 2.0)

    assert_equal [ "Come", "to", "me," ], words.map(&:text)
    assert_in_delta 0.0, words[0].start
    assert_in_delta 0.4, words[0].finish
    assert_in_delta 0.5, words[1].start
    assert_in_delta 0.8, words[2].start
  end

  test "without an alignment words share the audio by length" do
    words = Captions.words_for("one three", nil, 1.0)

    assert_equal %w[one three], words.map(&:text)
    assert_in_delta 0.0, words[0].start
    assert_in_delta 0.4, words[1].start
    assert_in_delta 1.0, words[1].finish
  end

  test "the ass file dims every word and fills each one until the next word starts" do
    Dir.mktmpdir do |dir|
      text = "Come to me, all you who toil"
      words = Captions.words_for(text, alignment_for(text), 3.0)
      path = Captions.write(File.join(dir, "k.ass"), words, duration: 3.4, size: [ 1080, 1920 ],
                            reference: "Matthew 11:28-30")
      ass = File.read(path)

      # Spoken words are white, words still to come are white at 42%, in Avenir Next Medium.
      assert_match(/Style: Karaoke,Avenir Next Medium,90,&H00FFFFFF,&H94FFFFFF,/, ass)
      assert_match(/Style: Heading,Avenir Next Demi Bold,79,&H00FFFFFF,&H00FFFFFF,&HFF000000,&HFF000000,-1,-1,/, ass)
      # "Come" starts at 0.0 and "to" at 0.5: it fills for 50 centiseconds.
      assert_includes ass, "{\\kf50}Come {\\kf30}to {\\kf40}me,"
      assert_includes ass, "Dialogue: 0,0:00:00.00,0:00:03.40,Card"
      assert_includes ass, "Heading,,0,0,0,,{\\pos(540,421)}Verse of the day"
      assert_includes ass, "Address,,0,0,0,,{\\pos(540,1058)}Matthew 11:28-30"
    end
  end

  test "the box is the same size whatever the scene says" do
    short = Captions.new(Captions.words_for("Amen.", nil, 1.0), duration: 1.0, size: [ 1080, 1920 ]).to_ass
    long_text = "Take my yoke on you, and learn from me, for I am gentle and humble, and you will find rest for your souls;"
    long = Captions.new(Captions.words_for(long_text, nil, 8.0), duration: 8.0, size: [ 1080, 1920 ]).to_ass

    card = ->(ass) { ass.lines.grep(/,Card,/).first.split(",,", 2).last }
    assert_equal card.call(short), card.call(long)
  end

  test "lines fit the box width" do
    text = ([ "wonderful" ] * 30).join(" ")
    captions = Captions.new(Captions.words_for(text, nil, 20.0), duration: 20.0, size: [ 1080, 1920 ])
    width = Captions.layout([ 1080, 1920 ]).text_area.width

    captions.to_ass.lines.grep(/,Karaoke,/).each do |line|
      words = line.split(",,", 3).last.gsub(/\{[^}]*\}/, "").strip
      assert_operator Captions.text_width(words, captions.body_size), :<=, width
    end
  end

  test "long narration shrinks the text, then turns the page" do
    text = ([ "word" ] * 90).join(" ")
    words = Captions.words_for(text, nil, 30.0)
    captions = Captions.new(words, duration: 30.0, size: [ 1080, 1920 ])
    karaoke = captions.to_ass.lines.grep(/,Karaoke,/)

    assert_in_delta Captions::MIN_BODY_SIZE, captions.body_size, 0.01
    starts = karaoke.map { |line| line[/\ADialogue: 2,([^,]+),/, 1] }.uniq
    assert_operator starts.size, :>, 1
    # The last page appears when its first word is spoken and ends the scene.
    assert_match(/\ADialogue: 2,0:00:\d\d\.\d\d,0:00:30\.00,Karaoke/, karaoke.last)
  end
end

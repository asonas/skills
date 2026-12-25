# frozen_string_literal: true

require 'minitest/autorun'
require 'stringio'
require_relative '../skills/yarukoto/scripts/yarukoto_quick_picker'

class YarukotoQuickPickerTest < Minitest::Test
  class Terminal < StringIO
    attr_accessor :winsize
    attr_reader :in_raw

    def tty? = true
    def wait_readable(*) = true

    def raw
      @in_raw = true
      yield
    ensure
      @in_raw = false
    end
  end

  def setup
    @rows = (1..8).map do |n|
      { 'id' => n.to_s, 'number' => n, 'title' => "項目#{n}", 'question' => "どうする#{n}？" }
    end
    @rows.last.merge!('number' => nil, 'question' => '更新しますか？')
  end

  def picker(keys, size = [15, 60], color: false)
    @input = Terminal.new(keys)
    @output = Terminal.new
    @output.winsize = size
    Yarukoto::QuickPicker.new(input: @input, output: @output, color: color)
  end

  def test_empty_screen_distinguishes_count_status_and_shortcuts
    picker('q', [24, 100], color: true).run { [] }
    screen = @output.string
    assert_includes screen, "\e[1;95m話すこと\e[0m"
    assert_includes screen, "\e[30;103m 全 0 件 \e[0m"
    assert_includes screen, "\e[92m今は返事待ちの質問がありません。\e[0m"
    assert_includes screen, "\e[30;104m r \e[0m 更新"
    assert_includes screen, "\e[1;96m/exit\e[0m"
    refute_includes screen, "\e[2m"
    assert_restored
  end

  def test_styles_leave_clipping_selection_and_user_text_intact
    @rows.first['title'] = "資料\e[31mの検索"
    [10, 21, 40, 100].each do |columns|
      frames = [false, true].map do |color|
        ui = picker("j/項目\r\r", [19, columns], color: color)
        assert_same @rows[1], ui.run { @rows }
        refute_includes @output.string, "\e[31m"
        @output.string
      end
      assert_equal frames.first.gsub(/\e\[[\d;]*m/, ''), frames.last.gsub(/\e\[[\d;]*m/, '')
      assert_includes frames.first, "\e[7m> #"
      assert_includes frames.last, "\e[30;106m> #"
      assert_includes frames.last, "\e[1;93m質問\e[0m"
    end
  end

  def test_navigation_and_repeat_run
    ui = picker("jjk\e[B\e[A\rq", [6, 24])
    assert_same @rows[1], ui.run { @rows }
    assert_includes @output.string, '全 8 件'
    assert_includes @output.string, '> #2  項目2'
    assert_nil ui.run { @rows }
    assert_restored
  end

  def test_no_selection_until_enter_and_empty_refresh
    calls = 0
    ui = picker("\rrjr\r")
    picked = ui.run { [[], @rows, @rows.reverse].fetch((calls += 1) - 1) }
    assert_same @rows[1], picked
    assert_includes @output.string, '今は返事待ち'
    assert_equal 3, calls
  end

  def test_search_does_not_submit_or_use_navigation_keys
    ui = picker("/q\u007f更新\r\r")
    assert_same @rows.last, ui.run { @rows }
    assert_includes @output.string, '1 / 8 件'
    assert_includes @output.string, '提案'
    assert_includes @output.string, '質問  更新しますか？'
    assert_nil picker("/該当なし\r\rq").run { @rows }
    assert_nil picker("\e[200~j\r\e[201~q").run { @rows }
  end

  def test_refocus_refreshes_hidden_list_and_preserves_item_and_search
    calls = 0
    picked = picker("j\e[O\e[I\r").run { (calls += 1) == 1 ? @rows : @rows.reverse }
    assert_same @rows[1], picked
    assert_equal 2, calls
    assert_includes @output.string, '親方に届きます'
    assert_includes @output.string, "\e[?1004l"
    picked = picker("/項目\e[I6\r\r").run { @rows }
    assert_same @rows[5], picked
  end

  def test_screen_sanitizes_data_and_wraps_fullwidth_text
    @rows.first['title'] = "A\e]0;X\a\nB"
    @rows.first['question'] = "あ" * 40 + "\u009b"
    assert_nil picker('q', [12, 19]).run { @rows }
    screen = @output.string
    refute_includes screen, "\e]"
    refute_includes screen, "\a"
    refute_includes screen, "\u009b"
    assert_includes screen, "質問  ああああああ\e[K\r\nあああああああああ"
    assert_equal 24, screen.count('あ')
    assert_equal 1, @rows.first['title'].count("\e")
  end

  def test_restore_on_interrupt_eof_and_exception
    ["\u0003", ''].each do |keys|
      assert_nil picker(keys).run { @rows }
      assert_restored
    end
    calls = 0
    ui = picker('r')
    assert_raises(RuntimeError) { ui.run { (calls += 1) == 1 ? @rows : raise('error') } }
    assert_restored
  end

  def assert_restored
    refute @input.in_raw
    assert @output.string.end_with?("\e[?25h\e[?1049l")
  end
end

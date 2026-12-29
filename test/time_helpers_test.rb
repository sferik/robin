# frozen_string_literal: true

require_relative "test_helper"

# The helper that keeps a test within one minute (test/test_helper.rb).
class TimeHelpersTest < RobinTest
  def test_in_one_minute_sleeps_again_if_it_wakes_early
    slept = in_one_minute_at(57, early: 0.25)

    assert_equal [3.0, 0.25], slept
  end

  def test_in_one_minute_goes_on_with_enough_of_the_minute_left
    assert_empty in_one_minute_at(55)
  end

  private

  # Runs in_one_minute from +second+ of a minute, with a clock that only
  # moves when it sleeps, the first time +early+ seconds too little.
  # Returns how long it slept each time.
  def in_one_minute_at(second, early: 0)
    now = Time.at(second)
    slept = []
    define_singleton_method(:sleep) do |seconds|
      now += seconds - (slept.empty? ? early : 0)
      slept << seconds
    end
    original = Time.method(:now)
    Time.define_singleton_method(:now) { now }
    in_one_minute
    slept
  ensure
    Time.define_singleton_method(:now, original)
  end
end

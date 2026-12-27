# frozen_string_literal: true

# Helpers for tests that would otherwise sleep: they wait for something to
# happen rather than for long enough, or move a fake clock.
module TimeTestHelpers
  # Waits until the block returns truthy or fails after +timeout+.
  def eventually(timeout: 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      result = yield
      return result if result
      flunk "condition not met within #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.02
    end
  end

  # Waits until every thread is asleep: waiting for a lock, a queue, a
  # condition variable or a sleep to end. (Or dead: a test that needs them
  # alive has to check. A thread waiting without the GVL, as the C
  # extension does, is neither: it reports itself running.)
  def until_asleep(*threads) = eventually { threads.all?(&:stop?) }

  # Runs the block with a monotonic clock that only moves when the block
  # changes the yielded array's one element, the time in seconds.
  def with_clock
    clock = [100.0]
    original = Process.method(:clock_gettime)
    Process.define_singleton_method(:clock_gettime) { |*args| (args == [Process::CLOCK_MONOTONIC]) ? clock.first : original.call(*args) }
    yield clock
  ensure
    Process.define_singleton_method(:clock_gettime, original)
  end

  # Runs the block with Robin's wall clock stopped at +ms+.
  def with_now(ms)
    original = Robin.method(:now_ms)
    Robin.define_singleton_method(:now_ms) { ms }
    yield
  ensure
    Robin.define_singleton_method(:now_ms, original)
  end
end

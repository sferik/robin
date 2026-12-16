# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/runtime"

class HealthServerTest < Minitest::Test
  include RuntimeTestHelpers

  cover "Robin::HealthServer*"

  class FakeLauncher
    attr_accessor :report

    def initialize = @report = {"healthy" => true, "status" => "ok"}

    def health = @report
  end

  # A client socket stand-in for #answer.
  class FakeClient
    attr_reader :log

    def initialize(read: "GET / HTTP/1.0\r\n\r\n", write: nil)
      @read = read
      @write = write
      @log = []
    end

    def readpartial(limit)
      @log << [:read, limit]
      raise @read if @read.is_a?(Class)

      @read
    end

    def write(data)
      @log << [:write, data]
      raise @write if @write
    end

    def close = @log << :close
  end

  def setup
    # A server thread that dies fails the test at once, rather than leave
    # it waiting for an answer.
    @abort = Thread.abort_on_exception
    Thread.abort_on_exception = true
    @launcher = FakeLauncher.new
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  end

  def teardown
    @server.stop
  ensure
    Thread.abort_on_exception = @abort
  end

  def test_response
    ok = Robin::HealthServer.response({"healthy" => true, "a" => 1})

    assert_equal "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 22\r\n" \
                 "connection: close\r\n\r\n{\"healthy\":true,\"a\":1}", ok
    bad = Robin::HealthServer.response({"healthy" => false})

    assert bad.start_with?("HTTP/1.1 503 Service Unavailable\r\n")
    assert bad.end_with?("content-length: 17\r\nconnection: close\r\n\r\n{\"healthy\":false}")
  end

  def test_serves_the_launchers_health
    assert_operator @server.port, :>, 0
    assert_equal Robin::HealthServer.response(@launcher.report), http_get(@server.port)
    @launcher.report = {"healthy" => false, "status" => "stale"}

    assert_includes http_get(@server.port), "503 Service Unavailable"
    thread = @server.instance_variable_get(:@thread)

    assert_equal "robin.health", thread.name
  end

  def test_listens_on_the_given_address
    assert_equal "127.0.0.1", @server.instance_variable_get(:@server).addr[3]
    server = Robin::HealthServer.new(@launcher, port: 0, bind: "0.0.0.0")

    # JRuby binds 0.0.0.0 as a dual-stack socket.
    assert_equal (RUBY_ENGINE == "jruby") ? "::" : "0.0.0.0", server.instance_variable_get(:@server).addr[3]
  ensure
    server&.stop
  end

  def test_listens_on_the_given_port
    port = TCPServer.open("127.0.0.1", 0) { |s| s.local_address.ip_port }
    server = Robin::HealthServer.new(@launcher, port: port, bind: "127.0.0.1")

    assert_equal port, server.port
    assert_equal Robin::HealthServer.response(@launcher.report), http_get(port)
  ensure
    server&.stop
  end

  def test_stop_ends_the_thread_then_closes_the_port
    thread = @server.instance_variable_get(:@thread)
    server = @server.instance_variable_get(:@server)
    close = server.method(:close)
    alive_at_close = []
    server.define_singleton_method(:close) do
      alive_at_close << thread.alive?
      close.call
    end
    answered = []
    @server.define_singleton_method(:answer) do |waiting, client|
      answered << client
      super(waiting, client)
    end
    started = monotonic
    @server.stop

    # Woken, the thread ends at once, before the port closes, and doesn't
    # take the wake-up for a client.
    assert_operator monotonic - started, :<, 0.5
    assert_equal [false], alive_at_close
    assert_empty answered
    assert_predicate @server.instance_variable_get(:@wake), :closed?
    assert_raises(Errno::ECONNREFUSED) { http_get(@server.port) }
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  end

  # A thread still waiting when #stop gives up on it finds the port closed.
  def test_serve_ends_quietly_when_the_port_is_closed
    @server.stop

    assert_nil @server.send(:serve)
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  end

  # JRuby 10.0's close can raise in the closing thread as it closes.
  def test_stop_when_closing_raises
    server = @server.instance_variable_get(:@server)
    close = server.method(:close)
    server.define_singleton_method(:close) do
      close.call
      raise IOError, "stream closed in another thread"
    end
    thread = @server.instance_variable_get(:@thread)
    @server.stop

    refute_predicate thread, :alive?
    assert_raises(Errno::ECONNREFUSED) { http_get(@server.port) }
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  end

  def test_stop_waits_up_to_a_second_for_the_thread
    joined = []
    thread = @server.instance_variable_get(:@thread)
    thread.define_singleton_method(:join) { |t| joined << t }
    @server.stop

    assert_equal [1], joined
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  end

  def test_answer_reads_the_request_then_responds_and_closes
    client = FakeClient.new
    waiting = {client => 1.0, :other => 2.0}
    @server.send(:answer, waiting, client)

    assert_equal [[:read, 16_384], [:write, Robin::HealthServer.response(@launcher.report)], :close], client.log
    assert_equal({other: 2.0}, waiting)
  end

  def test_clients_that_go_away_are_ignored
    [FakeClient.new(read: EOFError), FakeClient.new(write: Errno::EPIPE)].each do |client|
      @server.send(:answer, {}, client)

      assert_equal :close, client.log.last
    end
  end

  def test_a_silent_client_holds_up_no_one
    silent = Socket.tcp("127.0.0.1", @server.port)
    started = monotonic

    assert_includes http_get(@server.port), "200 OK"
    assert_operator monotonic - started, :<, 0.5
  ensure
    silent&.close
  end

  def test_a_silent_client_is_hung_up_on_after_a_second
    silent = Socket.tcp("127.0.0.1", @server.port)
    started = monotonic

    assert silent.wait_readable(5)
    assert_equal "", silent.read
    assert_in_delta 1, monotonic - started, 0.5
  ensure
    silent&.close
  end

  def test_too_many_silent_clients_hang_up_the_one_waiting_longest
    # A long read timeout, so only the limit hangs up on anyone, however
    # slowly the clients connect.
    @server.stop
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1", read_timeout: 30)
    first, second, *rest = Array.new(Robin::HealthServer::MAX_WAITING + 1) { connect(@server.port) }

    assert first.wait_readable(0.5)
    assert_equal "", first.read
    refute second.wait_readable(0.1)
    assert_includes http_get(@server.port), "200 OK"
  ensure
    [first, second, *rest].each { |s| s&.close }
  end

  def test_stop_hangs_up_on_waiting_clients
    silent = Socket.tcp("127.0.0.1", @server.port)
    http_get(@server.port) # the silent one was accepted before this one
    @server.stop

    assert silent.wait_readable(1)
    assert_equal "", silent.read
    @server = Robin::HealthServer.new(@launcher, port: 0, bind: "127.0.0.1")
  ensure
    silent&.close
  end

  def test_step_waits_until_a_clients_time_is_up
    reader, writer = IO.pipe
    waiting = {reader => 5.0}
    clock = [4.7, 4.99, 5.0]
    @server.define_singleton_method(:now) { clock.shift || 5.0 }
    started = monotonic
    @server.send(:step, waiting)

    assert_in_delta 0.3, monotonic - started, 0.2
    assert_equal({reader => 5.0}, waiting) # 4.99: not yet
    @server.send(:step, waiting)

    assert_empty waiting
    assert_predicate reader, :closed?
  ensure
    writer&.close
  end

  # A client's time can be up before the server gets to wait for it.
  def test_step_hangs_up_on_a_client_whose_time_is_already_up
    reader, writer = IO.pipe
    waiting = {reader => monotonic - 1}
    @server.send(:step, waiting)

    assert_empty waiting
    assert_predicate reader, :closed?
  ensure
    writer&.close
  end

  def test_accept_skips_connections_already_gone
    server = @server.instance_variable_get(:@server)
    waiting = {}
    [:wait_readable, Errno::ECONNABORTED].each do |outcome|
      server.define_singleton_method(:accept_nonblock) do |exception:|
        raise outcome unless outcome == :wait_readable && !exception

        outcome
      end
      @server.send(:accept, waiting)

      assert_empty waiting
    end
  end

  def test_keeps_serving_after_a_client_hangs_up
    Socket.tcp("127.0.0.1", @server.port, &:close)

    assert_includes http_get(@server.port), "200 OK"
  end

  private

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Connects, trying again while the listen queue is full: JRuby's is 50
  # long, and Windows refuses a connection past it rather than let the
  # client retry.
  def connect(port)
    tries = 0
    begin
      Socket.tcp("127.0.0.1", port)
    rescue Errno::ECONNREFUSED
      raise if (tries += 1) > 50

      sleep 0.01
      retry
    end
  end
end

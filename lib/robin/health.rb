# frozen_string_literal: true

require "socket"

module Robin
  # A tiny HTTP endpoint a server opens for liveness and readiness probes
  # (Kubernetes, load balancers, uptime monitors):
  #
  #   Robin.configure { |c| c.health_port = 7433 } # or --health-port, ROBIN_HEALTH_PORT
  #
  # Any GET answers 200 while the process is healthy and 503 otherwise,
  # with the details as JSON (see Launcher#health). Swarm children listen
  # on the port plus their index. `robin health` asks the same endpoint, for
  # exec probes.
  class HealthServer
    REASONS = {200 => "OK", 503 => "Service Unavailable"}.freeze
    READ_TIMEOUT = 1
    REQUEST_LIMIT = 16_384

    # Connections at most waiting for their request at once: a new one past
    # this hangs up on the one that has waited longest.
    MAX_WAITING = 64

    # The port listened on (assigned by the OS when given 0).
    attr_reader :port

    # +read_timeout+ is how long, in seconds, a client may wait before
    # sending its request.
    def initialize(launcher, port:, bind:, read_timeout: READ_TIMEOUT)
      @launcher = launcher
      @read_timeout = read_timeout
      @server = TCPServer.new(bind, port)
      @port = @server.local_address.ip_port
      # #stop closes the writer to wake the thread: closing the server
      # doesn't wake a thread waiting on it in IO.select on JRuby.
      @wake, @waker = IO.pipe
      @thread = Thread.new do
        Thread.current.name = "robin.health"
        serve
      end
    end

    # Wakes the thread and waits up to a second for it to end, then closes
    # the port.
    def stop
      @waker.close
      @thread.join(1)
      begin
        @server.close
      rescue IOError
        # JRuby 10.0 can raise, in the thread that closes the server, the
        # "stream closed in another thread" meant for one waiting on it.
        # It's closed all the same, and the error mustn't replace the one a
        # failed boot is stopping for.
      end
    end

    # The HTTP response for a Launcher#health report.
    def self.response(health)
      code = health.fetch("healthy") ? 200 : 503
      body = Robin.dump_json(health)
      "HTTP/1.1 #{code} #{REASONS.fetch(code)}\r\ncontent-type: application/json\r\n" \
        "content-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}"
    end

    private

    # Waits for connections and their requests together, so a client that
    # sends nothing holds up no one else: a probe is answered as soon as its
    # request arrives, however many silent connections are open.
    def serve
      waiting = {} #: Hash[IO, Float]
      loop { break unless step(waiting) }
    rescue IOError, SystemCallError
      # The port closed while the thread was still waiting.
    ensure
      waiting.each_key(&:close)
      @wake.close
    end

    # Waits until a connection or a request arrives, or the longest waiting
    # client's time is up, then handles what's ready. +waiting+ maps each
    # client to the time it must have sent its request by, earliest first.
    # Returns nil once #stop wakes it.
    def step(waiting)
      deadline = waiting.each_value.first
      timeout = [deadline - now, 0.0].max if deadline
      ready = readable([@wake, @server, *waiting.keys], timeout)
      return if ready&.include?(@wake)

      ready&.each { |io| io.equal?(@server) ? accept(waiting) : answer(waiting, io) }
      time = now
      waiting.select { |_, by| by <= time }.each_key { |client| hang_up(waiting, client) }
    end

    def accept(waiting)
      client = @server.accept_nonblock(exception: false)
      return if client == :wait_readable

      waiting[client] = now + @read_timeout
      return unless waiting.size > MAX_WAITING

      # (There are clients waiting: the one just added, at least.)
      oldest = waiting.each_key.first #: IO
      hang_up(waiting, oldest)
    rescue SystemCallError
      nil # the client went away before it was accepted
    end

    # Reads the request (whatever it says), answers and hangs up. The
    # request is read first: closing a socket with unread data resets the
    # connection, and the client could lose the answer.
    def answer(waiting, client)
      waiting.delete(client)
      client.readpartial(REQUEST_LIMIT)
      client.write(self.class.response(@launcher.health))
    rescue IOError, SystemCallError
      nil # the client went away
    ensure
      client.close
    end

    # The IOs ready to read within +timeout+ seconds (nil: no limit), or
    # nil when none are.
    # mutant:disable -- Kernel#select is IO.select.
    def readable(ios, timeout)
      # (Steep can't pick IO.select's overload for a server and its clients.)
      ready, = IO.select(ios, nil, nil, timeout) # steep:ignore UnresolvedOverloading
      ready
    end

    def hang_up(waiting, client)
      waiting.delete(client)
      client.close
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end

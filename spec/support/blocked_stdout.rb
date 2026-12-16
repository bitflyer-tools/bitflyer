# frozen_string_literal: true

require 'timeout'

module BlockedStdout
  def with_blocked_stdout(&block)
    original_stdout = $stdout
    IO.pipe do |_reader, writer|
      [4096, 1].each do |size|
        chunk = 'x' * size
        nil until writer.write_nonblock(chunk, exception: false) == :wait_writable
      end
      $stdout = writer
      Timeout.timeout(5, &block)
    ensure
      $stdout = original_stdout
    end
  end
end

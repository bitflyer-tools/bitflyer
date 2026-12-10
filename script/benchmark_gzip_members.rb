# frozen_string_literal: true

# Run from the repository root with ruby -Ilib script/benchmark_gzip_members.rb.
require 'benchmark'
require 'zlib'
require 'bitflyer/http'

connection = Bitflyer::HTTP::Connection.allocate
empty_member = Zlib.gzip('')
iterations = 300

puts "Ruby #{RUBY_VERSION}, #{iterations} iterations per input"
[100, 200, 400, 800, 1600, 3200].each do |members|
  compressed = empty_member * members
  inflater = Zlib::Inflate.new(32 + Zlib::MAX_WBITS)
  elapsed = Benchmark.realtime do
    iterations.times { connection.send(:inflate_members, inflater, compressed) { nil } }
  end
  inflater.close

  puts format('%<members>d members: %<ms>.1f ms', members: members, ms: elapsed * 1000)
end

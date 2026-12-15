# frozen_string_literal: true

# Run from the repository root with ruby -Ilib script/benchmark_gzip_members.rb.
require 'benchmark'
require 'zlib'
require 'bitflyer/http/content_decoder'

decoder = Bitflyer::HTTP.const_get(:ContentDecoder)
empty_member = Zlib.gzip('')
iterations = 300

puts "Ruby #{RUBY_VERSION}, #{iterations} iterations per input"
[100, 200, 400, 800, 1600, 3200].each do |members|
  chunks = [empty_member * members]
  elapsed = Benchmark.realtime do
    iterations.times { decoder.decode_chunks('gzip', chunks) { nil } }
  end

  puts format('%<members>d members: %<ms>.1f ms', members: members, ms: elapsed * 1000)
end

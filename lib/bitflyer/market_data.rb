# frozen_string_literal: true

require 'date'
require 'time'

module Bitflyer
  module MarketData
    def self.ohlcv(executions, interval:)
      raise ArgumentError, 'interval must be a positive integer' unless interval.is_a?(Integer) && interval.positive?

      # @type var buckets: Hash[Integer, Bucket]
      buckets = {}
      # @type var sizes: Hash[Integer | Float | String, volume]
      sizes = {}
      each_timed_execution(executions) do |execution, time|
        start = time.to_i.div(interval) * interval
        price = execution_price(execution.fetch('price'))
        size = cached_execution_size(sizes, execution.fetch('size'))
        id = execution_id(execution.fetch('id'))

        bucket = buckets[start]
        bucket ? bucket.add(time, id, price, size) : buckets[start] = Bucket.new(time, id, price, size)
      end
      buckets.keys.sort.map { |start| buckets.fetch(start).candle(Time.at(start).utc) }
    end

    def self.each_timed_execution(executions)
      # @type var previous_timestamp: String?
      previous_timestamp = nil
      # @type var previous_time: Time?
      previous_time = nil
      executions.each do |execution|
        timestamp = execution.fetch('exec_date')
        time = if previous_time && previous_timestamp.eql?(timestamp)
                 previous_time
               else
                 parsed = execution_time(timestamp)
                 previous_timestamp = timestamp.dup
                 previous_time = parsed
               end
        yield execution, time
      end
    end
    private_class_method :each_timed_execution

    def self.execution_id(value)
      return value if value.is_a?(Integer)

      raise ArgumentError, 'execution ID must be an integer'
    end
    private_class_method :execution_id

    def self.execution_time(value)
      ExecutionTime.parse(value)
    end
    private_class_method :execution_time

    module ExecutionTime
      UTC_TIMESTAMP = /\A(\d{4})-(\d{2})-(\d{2})T([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.(\d{3}))?Z\z/
      INVALID_TIMESTAMP = 'execution timestamp must be a string of at most 64 bytes and 9 fractional digits'

      def self.parse(value)
        raise ArgumentError, INVALID_TIMESTAMP unless value.is_a?(String) && value.bytesize <= 64

        parts = UTC_TIMESTAMP.match(value)
        return parse_iso8601(value) unless parts

        year = parts[1].to_i
        month = parts[2].to_i
        day = parts[3].to_i
        validate_date(year, month, day)
        Time.utc(year, month, day, parts[4].to_i, parts[5].to_i, parts[6].to_i, parts[7].to_i * 1000)
      end

      def self.parse_iso8601(value)
        raise ArgumentError, INVALID_TIMESTAMP if value.match?(/\.\d{10}/)

        timestamp = value.strip
        date = /\A(-?\d+)-(\d{2})-(\d{2})T/i.match(timestamp)
        raise ArgumentError, 'execution timestamp must contain a valid calendar date' unless date

        validate_date(date[1].to_i, date[2].to_i, date[3].to_i)
        clock = /\A(?:(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?|24:00:00(?:\.0+)?)(?=Z|[+-]|\z)/i
        raise ArgumentError, 'execution timestamp must contain a valid clock time' unless clock.match?(date.post_match)

        Time.iso8601(timestamp_with_offset(timestamp))
      end

      def self.validate_date(year, month, day)
        return if Date.valid_date?(year, month, day, Date::GREGORIAN)

        raise ArgumentError, 'execution timestamp must contain a valid calendar date'
      end

      def self.timestamp_with_offset(timestamp)
        offset = /(?:Z|[+-]\d{2}(?::?(\d{2}))?)\z/i.match(timestamp)
        raise ArgumentError, 'execution timestamp has invalid offset minutes' if offset && offset[1].to_i > 59

        offset ? timestamp : "#{timestamp}Z"
      end
      private_class_method :parse_iso8601, :validate_date, :timestamp_with_offset
    end
    private_constant :ExecutionTime

    SIZE_PATTERN = /\A[+-]?([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:e([+-]?[0-9]+))?\z/i
    SIZE_ERROR = 'execution size must be a finite decimal within the supported precision and exponent limits'
    # At half an ULP above Float::MAX, rounding overflows.
    INTEGER_SIZE_LIMIT = Float::MAX.to_i + (Float::MAX.to_i - Float::MAX.prev_float.to_i).div(2)
    private_constant :SIZE_PATTERN, :SIZE_ERROR, :INTEGER_SIZE_LIMIT

    def self.execution_price(value)
      return value if value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

      raise ArgumentError, 'execution price must be an integer or a finite float'
    end
    private_class_method :execution_price

    def self.cached_execution_size(sizes, value)
      sizes.fetch(value) do
        converted = execution_size(value)
        sizes.shift if sizes.size == 2
        sizes[value.dup.freeze] = converted
      end
    end
    private_class_method :cached_execution_size

    def self.execution_size(value)
      case value
      when Integer
        raise ArgumentError, SIZE_ERROR if value.abs >= INTEGER_SIZE_LIMIT

        return value
      when Float
        return float_size(value)
      when String
        # Its decimal representation is bounded below.
      else
        raise ArgumentError, SIZE_ERROR
      end

      decimal = validated_size_decimal(value)
      raise ArgumentError, SIZE_ERROR unless decimal

      Rational(decimal, exception: false) || raise(ArgumentError, SIZE_ERROR)
    end
    private_class_method :execution_size

    def self.float_size(value)
      raise ArgumentError, SIZE_ERROR unless value.finite?

      Rational(value.to_s)
    end
    private_class_method :float_size

    def self.validated_size_decimal(decimal)
      return unless decimal.bytesize <= 320 && decimal.ascii_only?

      parts = SIZE_PATTERN.match(decimal)
      return unless parts && parts[1].to_s.count('0-9') <= 309 && parts[2].to_i.abs <= 324

      normalized = decimal.sub(/\.(?=e|\z)/i, '')
      normalized if Float(normalized).finite?
    end
    private_class_method :validated_size_decimal

    class Bucket
      def initialize(time, id, price, size)
        @first_time = @last_time = time
        @first_id = @last_id = id
        @open = @high = @low = @close = price
        @volume = 0
        @pending_size = nil
        @pending_count = 0
        add_volume(size)
      end

      def add(time, id, price, size)
        if before_first?(time, id)
          @first_time = time
          @first_id = id
          @open = price
        elsif after_last?(time, id)
          @last_time = time
          @last_id = id
          @close = price
        end
        @high = price if price > @high
        @low = price if price < @low
        add_volume(size)
      end

      def candle(start)
        volume = rounded_volume(total_volume)
        raise ArgumentError, 'candle volume must be finite' unless volume.finite?

        { start: start, open: @open, high: @high, low: @low, close: @close, volume: volume }
      end

      private

      def add_volume(size)
        if size.is_a?(Integer)
          if @pending_size
            @volume = total_volume
            @pending_size = nil
          end
          @volume += size
        elsif size.equal?(@pending_size) || size.eql?(@pending_size)
          @pending_count += 1
        else
          @volume = total_volume
          @pending_size = size
          @pending_count = 1
        end
      end

      def total_volume
        size = @pending_size
        return @volume unless size

        subtotal = @pending_count == 1 ? size : size * @pending_count
        subtotal + @volume
      end

      def rounded_volume(total)
        return total.to_f if total.is_a?(Integer)

        # Round in units of the float spacing, which stays constant for subnormals.
        magnitude = total.abs
        exponent = magnitude.numerator.bit_length - magnitude.denominator.bit_length
        exponent += 1 if magnitude >= 2**exponent
        spacing_exponent = [exponent, Float::MIN_EXP].max - Float::MANT_DIG
        significand = (magnitude / (2**spacing_exponent)).round(half: :even)
        value = Math.ldexp(significand.to_f, spacing_exponent)
        total.negative? ? -value : value
      end

      def before_first?(time, id)
        time < @first_time || (time == @first_time && id < @first_id)
      end

      def after_last?(time, id)
        time > @last_time || (time == @last_time && id > @last_id)
      end
    end
    private_constant :Bucket
  end
end

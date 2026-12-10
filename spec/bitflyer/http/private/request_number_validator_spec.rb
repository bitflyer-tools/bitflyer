# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'

describe Bitflyer::HTTP::Private.const_get(:RequestNumberValidator, false) do
  it 'is private to the HTTP implementation' do
    expect { Bitflyer::HTTP::Private::RequestNumberValidator }
      .to raise_error(NameError, /private constant .*RequestNumberValidator/)
  end

  describe '.validate_json_number' do
    [1, 1.5].each do |value|
      it "accepts #{value.inspect}" do
        expect { described_class.validate_json_number(:amount, value) }.not_to raise_error
      end
    end

    [BigDecimal('1'), Rational(1, 1), Complex(1, 0), '1', Float::INFINITY, -Float::INFINITY, Float::NAN].each do |value|
      it "rejects #{value.inspect}" do
        expect { described_class.validate_json_number(:amount, value) }
          .to raise_error(ArgumentError, 'amount must be an Integer or a finite Float')
      end
    end
  end

  describe '.validate_integer' do
    it 'accepts an Integer' do
      expect { described_class.validate_integer('offset', 1) }.not_to raise_error
    end

    it 'rejects a Float' do
      expect { described_class.validate_integer('offset', 1.0) }
        .to raise_error(ArgumentError, 'offset must be an Integer')
    end
  end
end

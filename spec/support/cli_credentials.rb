# frozen_string_literal: true

module CliCredentials
  NONBLANK_ENV = { 'BITFLYER_API_KEY' => ' key ', 'BITFLYER_API_SECRET' => "secret\t" }.freeze

  INVALID_PAIRS = {
    'both credentials are missing' => [nil, nil],
    'the key is missing' => [nil, 'secret'],
    'the secret is missing' => ['key', nil],
    'the key is empty' => ['', 'secret'],
    'the secret is empty' => ['key', ''],
    'the key contains only ASCII whitespace' => [" \t\n", 'secret'],
    'the secret contains only ASCII whitespace' => ['key', " \t\n"],
    'the key contains only Unicode whitespace' => ["\u3000\u00A0", 'secret'],
    'the secret contains only Unicode whitespace' => ['key', "\u3000\u00A0"]
  }.freeze
end

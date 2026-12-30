---
layout: default
title: Getting started
---

# Getting started

Use the bitflyer Ruby gem to list available markets and fetch an order book from
the bitFlyer Lightning public HTTP API. These requests require no API key.

## Install the gem

The published gem (2.1.0) requires Ruby 3.1 or later. Install it from RubyGems:

```sh
gem install bitflyer
```

See the [v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md)
for the matching API documentation.

If you already manage your application's dependencies with Bundler, run
`bundle add bitflyer` instead. Run the script below with
`bundle exec ruby market_snapshot.rb` in that application.

## List markets and fetch an order book

Save the following as `market_snapshot.rb`:

```ruby
require 'bitflyer'
require 'pp'

client = Bitflyer.http_public_client

puts 'Available markets:'
pp client.markets

product_code = ARGV.fetch(0, 'BTC_JPY')
puts "Order book for #{product_code}:"
pp client.board(product_code: product_code)
```

Run it with the default product code:

```sh
ruby market_snapshot.rb
```

The script prints the market list followed by a snapshot with bids (buy
orders) and asks (sell orders). To fetch another market, pass one of the
`product_code` values from the market list as the first argument:

```sh
ruby market_snapshot.rb ETH_JPY
```

The hosted guides for [public HTTP](public-http.md), [authenticated HTTP](private-http.md),
[realtime subscriptions](realtime.md), and [troubleshooting](troubleshooting.md)
describe the API on `master`.

## Use the interactive console from a checkout

The repository includes `bitflyer-console`, an IRB session with clients already
set up. The RubyGems release 2.1.0 predates this executable. A checkout of
`master` requires Ruby 3.3 or later. Use the Ruby and
Bundler versions in the [development setup guide](https://github.com/bitflyer-tools/bitflyer/blob/master/CONTRIBUTING.md#set-up-the-development-environment).
From the root of a checkout, install the dependencies and start the console:

```sh
bundle install
bundle exec ruby exe/bitflyer-console
```

At the IRB prompt, use `public_client` to fetch the order book, then type `exit`
to leave the session:

```ruby
public_client.board(product_code: 'BTC_JPY')
```

Set both `BITFLYER_API_KEY` and `BITFLYER_API_SECRET` in the environment before
starting the console to also get a `private_client`. If either value is missing,
empty, or contains only whitespace, the console provides only `public_client`.
The console disables saving IRB history for sessions with a `private_client`.
See the [private HTTP API reference](private-http.md) for available methods.

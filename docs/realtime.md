---
layout: default
title: Realtime subscriptions
---

# Realtime subscriptions

**Requires master** for the subscription example and live order book. These
sections use `subscribe`, `unsubscribe`, `subscription_failed`, `shutdown`,
and `order_book`, which were added after 2.1.0. For callback examples that
work with the published gem, see the
[v2.1.0 realtime documentation](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md#realtime-api).

Use the [source checkout instructions](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#run-examples-from-source),
save the subscription example as `realtime_subscription.rb` in that checkout,
and run it from the repository root:

```sh
bundle exec ruby realtime_subscription.rb
```

Use `Bitflyer.realtime_client` for public market data. For private order
events, pass your API key and secret as positional arguments to
`Bitflyer.realtime_client(key, secret)`. Private callbacks receive events
after authentication and subscription acknowledgment on the current connection.

## Channel names

Replace `<product_code>` with the product code, for example `BTC_JPY`.
The setter examples below are built into the client. See
[`channels.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/channels.rb)
for the full list of product codes with built-in setters.

| Events | Socket.IO channel | Ruby setter example |
| --- | --- | --- |
| Order book snapshots | `lightning_board_snapshot_<product_code>` | `board_snapshot_btc_jpy=` |
| Order book updates | `lightning_board_<product_code>` | `board_btc_jpy=` |
| Ticker | `lightning_ticker_<product_code>` | `ticker_btc_jpy=` |
| Executions | `lightning_executions_<product_code>` | `executions_btc_jpy=` |
| Child order events | `child_order_events` | `child_order_events=` |
| Parent order events | `parent_order_events` | `parent_order_events=` |

## Register and remove callbacks

Pass the full channel name as a string or symbol to `subscribe(channel_name)`
and give it a block that takes one decoded message. A built-in setter takes a
lambda and registers it for the same channel. Registering a second callback
for a channel replaces the first and reuses any pending or acknowledged subscription.

```ruby
require 'bitflyer'

client = Bitflyer.realtime_client
begin
  client.subscription_failed = ->(channel, error) { warn "#{channel}: #{error}" }
  client.subscribe('lightning_ticker_BTC_JPY') { |ticker| p ticker }
  puts 'Press Enter to stop watching BTC_JPY.'
  $stdin.gets
  client.unsubscribe('lightning_ticker_BTC_JPY')
ensure
  client.shutdown
end
```

`unsubscribe(channel_name)` removes the callback and discards its pending
events. A callback already running can finish. The client restores registered
subscriptions on reconnect. Call `shutdown` when you finish using the client
to close the connection and stop automatic reconnection.

Low-level transport observers registered with `Transport#on(:close)` run
after internal close handling. Each realtime client shares one observer worker
across reconnects and retains one pending notification. A new close with an
observer replaces any pending notification and carries its own close reason.

If an open observer, message observer, close observer, or `disconnected`
callback exits its worker thread, a replacement worker resumes pending delivery
without waiting for another event.

Each connection queues up to 256 outbound WebSocket frames and 8 MiB of
encoded frame data, including automatic pong replies. If either limit would
be exceeded, the client discards the queued frames, closes the connection,
and reconnects through its normal retry flow.

After setup, subscription and order book changes queue their commands for the
session writer. Callbacks can update their watchlists while a write is in progress.

For subscriptions added after setup, `subscription_failed` receives the channel
as a symbol and the error if the server rejects the request or fails to
acknowledge it within 10 seconds of the writer starting the request. An
acknowledgment at or after the deadline also triggers the timeout. Call
`subscribe` again to retry on the same connection.

The client ignores malformed subscription acknowledgments, including those with
invalid Unicode. A corrected acknowledgment can still arrive before the original
setup or runtime deadline.

## Inspect the connection heartbeat

On `master`, read these values from the realtime client inside
`client.ready = -> { ... }` to inspect the current connection after setup.
The durations are in milliseconds, while the timestamps are in Unix seconds.

| Client method | Meaning |
| --- | --- |
| `ping_interval` | Minimum time between pings. Defaults to 25,000 ms if the server omits `pingInterval`. |
| `ping_timeout` | Time to wait for a pong after the ping write completes. Defaults to 60,000 ms if the server omits `pingTimeout`. |
| `last_ping_at` | Time the last ping write completed. |
| `last_pong_at` | Time the client last accepted a pong. |

Replacing the connection resets all four values to `nil`. Socket.IO setup
sets both timestamps to the current time, so equal timestamps immediately
after setup do not prove that a ping and pong have been exchanged.
If the pong deadline expires, the client closes the connection on the next
heartbeat check and reconnects when automatic reconnection is enabled.

## Record live executions

**Requires master** for `bitflyer-record-executions`.

Pass one product code from the [market list](getting-started.md#list-markets-and-fetch-an-order-book).
The recorder accepts groups of uppercase ASCII letters and digits separated
by single underscores. Use `BTC_JPY`, for example, instead of `BTC/JPY`.

```sh
bitflyer-record-executions BTC_JPY > btc-jpy.ndjson
```

Run `bitflyer-record-executions --help` or `bitflyer-record-executions -h`
to print usage to stdout and exit with status 0. A missing or malformed
product code or an extra argument prints usage to stderr and exits with
status 1. Neither case opens a connection.

The recorder subscribes to public executions without API credentials and
writes one JSON object per line in arrival order. Press Ctrl-C or send SIGTERM
to stop the capture. If output is blocked when you stop, the final line may
be incomplete.

The recorder preserves decimal prices and sizes as JSON numbers without
rounding them through Ruby `Float`. Ordinary realtime callbacks still receive
`Integer` and `Float` by default. For exact replay, require `bigdecimal` and
parse each complete line with `JSON.parse(line, decimal_class: BigDecimal)`.

From a source checkout, use `bundle exec exe/bitflyer-record-executions` in
place of the installed command. Connection and subscription diagnostics go to
stderr and include UTC timestamps. `Connection setup complete` refers
only to the realtime connection. The server may still need to acknowledge
the execution subscription and can still reject it.

A blocked stderr can cause diagnostics to be skipped or truncated. A blocked
stdout does not delay disconnect warnings or prevent the recorder from
exiting on subscription rejection, including after a reconnect.
The client resubscribes on reconnect. Trades can be
missing across disconnects or when the client's callback queue fills. The
recorder reports a possible gap on stderr when either callback queue budget
is exceeded, even while stdout is blocked. It retries the overflow diagnostic
while stderr would block and combines repeated drops into one pending warning.
A single writer preserves execution order. While it writes a batch, the
recorder buffers up to 1,024 additional batches or 8 MiB of NDJSON, whichever
limit is reached first. If a new batch would exceed either limit, the recorder
drops that entire batch and warns of an output queue overflow on stderr.
After the client stops accepting callbacks, the recorder checks both queues
for drops one last time and makes one nonblocking attempt to report each
pending warning.
The recorder does not backfill missing trades. If a batch is not an array of
JSON objects, the recorder rejects the entire batch before writing any of it,
reports the error on stderr, and exits with a nonzero status. A reported
subscription error or output failure also stops the recorder with a nonzero
exit status.

Realtime clients can call `take_callback_overflow` to check and clear a
client-wide flag for market-data callbacks dropped by either queue budget.
The flag combines drops across channels and persists across reconnects until read.

Read up to 1,000 newline-terminated execution records into one-minute candles.
The example skips an unterminated final line and passes each complete record
to `JSON.parse`. Any parse error from the installed JSON parser propagates to
the caller. Some parser versions accept comments outside JSON strings. With
those versions, an otherwise valid execution containing a comment contributes
to the candle.

The example uses the default `JSON.parse` settings because `ohlcv` accepts
only `Integer` or `Float` prices. This can round decimal
prices and sizes during replay, even when the recording retains every digit.

```ruby
require 'bitflyer'
require 'json'

File.open('btc-jpy.ndjson') do |file|
  complete_lines = file.each_line("\n").lazy.take_while { |line| line.end_with?("\n") }
  executions = complete_lines.take(1_000).map { |line| JSON.parse(line) }
  p Bitflyer::MarketData.ohlcv(executions, interval: 60)
end
```

### Resume a capture

Use `>>` for the same product only if the file is empty or ends with a
complete, newline-terminated JSON record. After the previous recorder has
stopped, run the following to remove any bytes after the last newline before
appending. If there is no newline, the file contains no complete NDJSON lines
and the command removes the entire fragment.

```sh
ruby -e '
  File.open(ARGV.fetch(0), "r+b") do |capture|
    complete_bytes = 0
    capture.each_line do |line|
      complete_bytes += line.bytesize if line.end_with?("\n")
    end
    capture.truncate(complete_bytes)
  end
' btc-jpy.ndjson &&
  bitflyer-record-executions BTC_JPY >> btc-jpy.ndjson
```

To keep the interrupted file as-is, start the next capture in a new file.
Choose a filename that does not already exist.

```sh
bitflyer-record-executions BTC_JPY > btc-jpy-next.ndjson
```

## Track an order book

`client.order_book(product_code: 'BTC_JPY')` subscribes to snapshots and
updates. Repeated calls for the same product return the same read-only handle.

| Method | Result |
| --- | --- |
| `book.ready?` | `true` once the book has a valid snapshot and the server has acknowledged the update subscription on the current connection. |
| `book.top_of_book` | An immutable view with `best_bid`, `best_ask`, and `spread`, or `nil` while the book is unavailable. |
| `book.current` | The same fields plus `bids` (highest price first) and `asks` (lowest price first), or `nil` while the book is unavailable. |

Each level has a `price` and a `size`. The book uses `Integer` and `Float` even
when you pass `decimal_class: BigDecimal` to `Bitflyer.realtime_client`. Raw
callbacks still receive fractional values as `BigDecimal` in that case.

A ready book can have an empty side.
In that case, the corresponding best level and the spread are both `nil`.
When both sides have levels, the spread is the best ask price minus the best
bid price.

Read both sides from one view so they reflect the same update. Check the
view itself because the client can disconnect between calls:

```ruby
book = client.order_book(product_code: 'BTC_JPY')
if (view = book.current)
  p view.bids.first(5).map { |level| [level.price, level.size] }
  p view.asks.first(5).map { |level| [level.price, level.size] }
else
  puts "Waiting for an order book snapshot"
end
```

After a disconnect, keep the handle and wait for a fresh snapshot.
Calling `release_order_book(product_code:)` makes the handle unavailable
permanently. A later `order_book` call creates a new handle.
Releasing the book removes its snapshot and delta feed registrations. Each feed
stays subscribed if you explicitly registered it with `subscribe`, with or without
a block.

To stop receiving both feeds, release the book and call `unsubscribe` for each
feed to remove any explicit registrations:

```ruby
client.release_order_book(product_code: 'BTC_JPY')
client.unsubscribe(:lightning_board_snapshot_BTC_JPY)
client.unsubscribe(:lightning_board_BTC_JPY)
```

See the README for [order book examples](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#live-order-book)
and [connection status callbacks](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#connection-status-monitoring).

# bitflyer
<!-- ALL-CONTRIBUTORS-BADGE:START - Do not remove or modify this section -->
[![All Contributors](https://img.shields.io/badge/all_contributors-4-orange.svg?style=flat-square)](#contributors-)
<!-- ALL-CONTRIBUTORS-BADGE:END -->
[![CI](https://github.com/bitflyer-tools/bitflyer/actions/workflows/test.yml/badge.svg?branch=master)](https://github.com/bitflyer-tools/bitflyer/actions/workflows/test.yml)
[![Gem Version](https://badge.fury.io/rb/bitflyer.svg)](https://badge.fury.io/rb/bitflyer)
[![Code Climate](https://codeclimate.com/github/bitflyer-tools/bitflyer/badges/gpa.svg)](https://codeclimate.com/github/bitflyer-tools/bitflyer)
[![Libraries.io dependency status for GitHub repo](https://img.shields.io/librariesio/github/bitflyer-tools/bitflyer.svg)](https://libraries.io/github/bitflyer-tools/bitflyer)
![](http://ruby-gem-downloads-badge.herokuapp.com/bitflyer?type=total)
![GitHub](https://img.shields.io/github/license/bitflyer-tools/bitflyer.svg)

bitflyer is a gem for Ruby developers who want to fetch market data and manage orders through the [bitFlyer Lightning API](https://lightning.bitflyer.jp/docs).

## Installation

The published gem (2.1.0) requires Ruby 3.1 or later.

```sh
gem install bitflyer
```

Use the [v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md)
for the matching API documentation.

### Install from source

To install a gem built from `master`, use Ruby 3.4 or later and run:

```sh
git clone --branch master https://github.com/bitflyer-tools/bitflyer.git
cd bitflyer
gem build bitflyer.gemspec --output bitflyer-from-source.gem
gem install ./bitflyer-from-source.gem
```

## Quick start

After installing the gem, run this command to print the public BTC/JPY order book snapshot. The public client works without API credentials.

```sh
ruby -r bitflyer -e 'p Bitflyer.http_public_client.board(product_code: "BTC_JPY")'
```

To explore the public API interactively, start IRB with the gem loaded:

```sh
irb -r bitflyer
```

Then run this in IRB:

```ruby
public_client = Bitflyer.http_public_client
public_client.board(product_code: 'BTC_JPY')
```

See the [getting started guide](docs/getting-started.md) for a script that lists markets and fetches an order book.

## Features

- Fetch markets, order book snapshots, tickers, and executions over public HTTP.
- Read balances and positions and place or cancel orders over authenticated HTTP.
- Subscribe to live market data and authenticated order events.
- On `master`, fetch funding rates and board state, iterate through execution and balance history one page at a time, and track a live order book.

The public HTTP client can list market product codes without API credentials.

![Terminal output from listing bitFlyer market product codes, including BTC_JPY and ETH_JPY](.github/images/public-markets.png)

## Configuration

Pass your API key and secret as positional arguments when creating an authenticated client.

| Client | Public access | Authenticated access |
| --- | --- | --- |
| HTTP | `Bitflyer.http_public_client` | `Bitflyer.http_private_client(key, secret)` |
| Realtime | `Bitflyer.realtime_client` | `Bitflyer.realtime_client(key, secret)` |

The Ruby client factories do not read environment variables. If you store
credentials in the environment, read them in your application:

```ruby
require 'bitflyer'

key = ENV.fetch('BITFLYER_API_KEY')
secret = ENV.fetch('BITFLYER_API_SECRET')
private_client = Bitflyer.http_private_client(key, secret)
```

On `master`, two commands read `BITFLYER_API_KEY` and `BITFLYER_API_SECRET` directly:

- [`bitflyer-console`](docs/getting-started.md#use-the-interactive-console-from-a-checkout)
  provides a `public_client` and adds a `private_client` when both variables are set.
- [`bitflyer-export`](docs/private-http.md#export-account-history-as-csv)
  requires both variables to export account history. If either is missing or blank,
  the command exits with status 2 before making a request.

See [Troubleshooting](docs/troubleshooting.md) for authentication and connection errors.

### Decimal precision in private HTTP responses

**Requires master**. By default, the private HTTP client parses JSON decimals
as `Float`. To preserve decimal precision in balances and executions, add
`bigdecimal` to your Gemfile and use the credentials above:

```ruby
require 'bigdecimal'

private_client = Bitflyer.http_private_client(key, secret, decimal_class: BigDecimal)
```

This setting affects only responses for this client. JSON integers remain
`Integer`. Order prices and sizes still require an `Integer` or a finite
`Float`. Passing a `BigDecimal` for either raises `ArgumentError`.

### Decimal precision in realtime callbacks

**Requires master**. Realtime callbacks receive JSON decimals as `Float` by
default. To preserve decimal precision, add `bigdecimal` to your Gemfile and
create the client in the [subscription example](docs/realtime.md#register-and-remove-callbacks)
with `decimal_class: BigDecimal`:

```ruby
require 'bigdecimal'

client = Bitflyer.realtime_client(decimal_class: BigDecimal)
```

For private order events, use `Bitflyer.realtime_client(key, secret, decimal_class: BigDecimal)`.
The setting applies only to this client. JSON integers remain `Integer`.

### HTTP proxy

The public and authenticated HTTP clients use Ruby's `Net::HTTP` proxy settings.
On `master`, set `http_proxy` to an `http://` URL to tunnel HTTPS API requests
through an HTTP proxy. For example:

```sh
export http_proxy=http://proxy.example.com:8080
```

Include `api.bitflyer.jp` in the comma-separated `no_proxy` list to connect to
the HTTP API directly. The realtime client opens its own connection and does
not use these proxy settings.

## Run examples from source

The examples marked **Requires master** use APIs added after v2.1.0.
A checkout of `master` requires Ruby 3.4 or later. To run these examples,
clone the repository and install its dependencies. Use the Ruby version
in [.ruby-version](.ruby-version) and the Bundler version under `BUNDLED WITH`
in [Gemfile.lock](Gemfile.lock).

```sh
git clone --branch master https://github.com/bitflyer-tools/bitflyer.git
cd bitflyer
bundle install
```

Save the example as `example.rb` in the checkout and run it from that directory
with `bundle exec ruby -r bitflyer example.rb`. Bundler loads bitflyer from the
checkout through its Gemfile.

## Usage

This reference describes `master`. Examples marked **Requires master** follow
the [source checkout instructions](#run-examples-from-source).

See https://lightning.bitflyer.jp/docs for details.

### HTTP API

See [public.rb](./lib/bitflyer/http/public.rb) / [private.rb](./lib/bitflyer/http/private.rb) for method definition.

For a complete 2xx HTTP response, the client returns the parsed Ruby value if the body is valid JSON
within the default `JSON.parse` nesting limit of 100 levels.
The client returns the original string unchanged if the body contains invalid UTF-8, is empty,
exceeds the nesting limit, or is non-JSON text (including JSON with comments outside strings).
If the response has no body, the client returns `nil`.

If the connection closes before the response headers end or before the declared body length is
received, the client retries a GET once and raises `EOFError` if the retry is also incomplete.
A POST raises `EOFError` without retrying.
This also applies when the connection closes before the proxy's CONNECT response headers end.
Once the HTTP session has started, a connection reset or read timeout can also
trigger a GET retry. The limit is one retry per GET across all failures.
HTTP error statuses, `Net::OpenTimeout`, and expired request deadlines do not trigger retries.

For each authenticated GET attempt, the client reads the current time in whole
seconds and signs the request again. Both attempts can have the same timestamp
and signature if they occur within the same second.

Each HTTP request has a 30-second deadline covering the wait for another request on the same client,
connection establishment, the full response, and any GET retry. An expired request raises
`Bitflyer::HTTP::RequestTimeoutError` (a subclass of `Timeout::Error`). If it expires while waiting,
the active request keeps its connection. If it expires while using the connection, the client closes
that connection and the next request opens a new one.

The client never requests byte ranges, so it rejects `206 Partial Content` before parsing JSON.
Both 206 and responses outside the 2xx range raise `Bitflyer::HTTP::ResponseError`.
The error provides the numeric HTTP status in `status`
and the raw response body in `body`.

The HTTP response status line and headers share a 64 KiB (65,536 byte) limit, including
informational responses and line endings. Exceeding this limit raises
`Bitflyer::HTTP::ResponseHeadersTooLargeError` and closes the connection. The next request
opens a new connection.

The HTTP client rejects `https://` proxy URLs with `ArgumentError` before opening a connection.

When an HTTPS connection uses an HTTP proxy, the CONNECT status lines and headers share
a separate 64 KiB limit across informational replies and the final response. Exceeding
it raises the same error and closes the proxy socket before the TLS handshake with the origin.
If the proxy answers CONNECT with `407 Proxy Authentication Required`, the client raises
`Net::HTTPClientException` during connection setup, with `error.response.code` set to the string `"407"`.

Chunked responses have a separate 64 KiB (65,536 byte) limit shared by the chunk-size lines,
extensions, and trailer section, including their line endings. Exceeding this limit raises
`Bitflyer::HTTP::ResponseChunkMetadataTooLargeError` and closes the connection. The next
request opens a new connection.

If `Transfer-Encoding` is present, the client accepts only a single `chunked` coding.
Unsupported or repeated transfer codings, malformed or conflicting `Content-Length` values
in fixed-length responses, invalid chunk-size lines, and invalid chunk-data terminators
raise `Net::HTTPBadResponse` and close the connection. The next request opens a new connection.

The client accepts responses without `Content-Encoding` or with a single `identity`,
`gzip`, `x-gzip`, or `deflate` coding. Unknown, empty, or multiple codings and compressed
responses with `Content-Range` raise `Net::HTTPBadResponse` before the body is read.
The next request opens a new connection.

Automatic decompression requires gzip members for `gzip` and `x-gzip` and a single
zlib-wrapped stream for `deflate`. A mismatched format raises `Zlib::DataError`.
A missing or truncated stream raises `Zlib::BufError`. A complete stream encoding
empty content returns an empty string. Responses without a body skip decompression.

Each HTTP response body is limited to 10 MiB (10,485,760 bytes) after automatic decompression.
For gzip responses, the limit applies to the combined output of all members.
Exceeding this limit raises `Bitflyer::HTTP::ResponseTooLargeError` for any HTTP status and closes
the connection. The next request opens a new connection.

`cancel_child_order`, `cancel_parent_order`, and `parent_order` require exactly one
order ID or order acceptance ID. They raise `ArgumentError` before sending a request
if neither identifier or both identifiers are non-nil.

`send_child_order`, `cancel_child_order`, `cancel_parent_order`, and `cancel_all_child_orders`
default `product_code` to `BTC_JPY` when omitted, but raise `ArgumentError` before sending a
request if `product_code: nil` is passed explicitly.

`send_child_order` requires a string `child_order_type`, plus `side` and `size`. A `LIMIT` order
also requires `price`. Missing or nil required values and non-string order types raise
`ArgumentError` before an HTTP request is made.

`send_parent_order` takes an array of condition hashes with symbol or string keys.
Provide one condition for `SIMPLE` (the default), two for `IFD` or `OCO`, and three for `IFDOCO`.
An incorrect condition count raises `ArgumentError` before an HTTP request is made.
Each condition requires `product_code`, `condition_type`, `side`, and `size`. `LIMIT` and `STOP_LIMIT` require
`price`, `STOP` and `STOP_LIMIT` require `trigger_price`, and `TRAIL` requires `offset`.
Symbol and string keys may be mixed. Missing or nil required values and keys that collide after
conversion to strings raise `ArgumentError` before an HTTP request is made.

Order quantities and prices accept integers and finite floats. This also applies to the trigger price
in parent order conditions. Pass expiration minutes as integers and `TRAIL` offsets as positive integers. The client
raises `ArgumentError` before sending an order with an unsupported value such as a `BigDecimal`.

#### Example

```ruby
require 'bitflyer'

private_client = Bitflyer.http_private_client('YOUR_API_KEY', 'YOUR_API_SECRET')
p private_client.positions # will print your positions
```

Each HTTP client can reuse its HTTPS connection after up to 10 seconds of idle time if the server
keeps it open. Call `client.close` to release it. The next request on that client opens a new connection.

`withdraw` requires non-`nil` `bank_account_id` and `amount` keywords. The amount must be an integer
or a finite float. Unsupported amounts raise `ArgumentError` before an HTTP request is sent.
Omit `currency_code` to send `JPY`. Passing `currency_code: nil` raises `ArgumentError` before sending the request.
Pass `code` to include a two-factor authentication code when required.

#### Chat history

`chats` formats a `Time` cutoff as a UTC timestamp with milliseconds and no timezone suffix.
String cutoffs are passed through as supplied. The default cutoff is five days before the current time.

#### Crypto CFD funding rates

**Requires master** for `funding_rate` and `funding_rate_history`.

Use the public HTTP client to fetch the upcoming funding rate and its UTC settlement time,
or to retrieve past rates in descending order by calculation time.
Both methods raise `ArgumentError` before sending a request if `product_code` is `nil`.

```ruby
require 'bitflyer'

public_client = Bitflyer.http_public_client
upcoming = public_client.funding_rate(product_code: 'FX_BTC_JPY')
p upcoming.values_at('current_funding_rate', 'next_funding_rate_settledate')

history = public_client.funding_rate_history(
  product_code: 'FX_BTC_JPY',
  from: '2024-04-14T00:00:00',
  to: '2024-04-16T00:00:00',
  count: 10
)
p history
```

Pass `from` and `to` as UTC timestamp strings. Both bounds are optional and apply to
`calculation_date`. The API defaults to 100 records and accepts at most 500 per request.
When you supply `from`, the API selects the oldest matching records up to `count` and
returns them newest first.

#### Crypto CFD margin change history

**Requires master** for `collateral_history`.

Use the private HTTP client to fetch one page of margin changes. The optional `count`
sets the page size, and `before` and `after` set exclusive bounds on record IDs.

```ruby
require 'bitflyer'

private_client = Bitflyer.http_private_client('YOUR_API_KEY', 'YOUR_API_SECRET')
history = private_client.collateral_history(count: 10)
history.each do |record|
  p record.values_at('date', 'currency_code', 'change', 'amount', 'reason_code')
end
```

Each record includes the margin change in `change`, the resulting balance in `amount`,
and the reason code and timestamp as returned by bitFlyer.
See the [margin change history API documentation](https://lightning.bitflyer.com/docs?lang=en#get-margin-change-history).

#### Stream execution history

**Requires master** for `each_execution`.

On either HTTP client, `each_execution` fetches pages on demand and yields executions
in API response order. It uses the page's lowest ID as the next exclusive `before`
cursor, which can differ from the last ID yielded. Use `after` to set an exclusive lower bound.
Before each request, the iterator stops if no integer ID fits strictly between
`after` and the current `before` cursor.

For a resumable export, fetch one page at a time with `max_pages: 1`. Save the page's
lowest ID only after processing every execution successfully. Pass that saved ID as
`before` to fetch the next page.

If processing stops mid-page, replay it with the previous completed page's cursor
(or the original `before`, including `nil`, if no page was completed). Keep the same
filters and deduplicate executions by ID. For example, if a page returns 95, 90, 92
and you stop after 90, resuming with `before: 90` would skip 92. Replay the page,
skip 95 and 90, process 92, then save 90 to fetch older executions such as 80.

The [public `/v1/executions` endpoint](https://lightning.bitflyer.com/docs?lang=en#execution-history)
limits history retrieved with `before` to the most recent 31 days. To resume a public backfill,
use a completed page's minimum ID within that window. A saved ID cannot retrieve older history.

```ruby
require 'bitflyer'

# Implement the load, export, and save helpers using your application's durable storage.
# Use a separate export key for each client and set of filters.
def export_execution_page(client, export_key, **filters)
  cursor = load_completed_page_cursor(export_key)
  page = client.each_execution(**filters, before: cursor, count: 50, max_pages: 1).to_a

  page.each { |execution| export_execution_once(export_key, execution) } # Deduplicate by ID.
  page_minimum_id = page.map { |execution| execution.fetch('id') }.min
  save_completed_page_cursor(export_key, page_minimum_id) if page_minimum_id
end

export_execution_page(Bitflyer.http_public_client, 'public-BTC_JPY', product_code: 'BTC_JPY')

private_client = Bitflyer.http_private_client('YOUR_API_KEY', 'YOUR_API_SECRET')
acceptance_id = 'YOUR_ORDER_ACCEPTANCE_ID'
export_execution_page(private_client, acceptance_id, child_order_acceptance_id: acceptance_id)
```

`max_pages` caps page fetches per traversal and defaults to 10. Each page fetch can make a
second HTTP attempt if the GET is retried, so `max_pages: 1` allows one page fetch and up to
two HTTP attempts. Set `max_pages: 0` to skip fetching. Iteration also stops when a page is
empty, when the cursor stops moving backward, or when the caller stops consuming the
enumerator. Request errors propagate to the caller.

#### Stream account balance history

**Requires master** for `each_balance_history`.

Use `each_balance_history` on the private HTTP client to fetch pages on demand and yield one
balance entry at a time in API response order. Each page's lowest ID becomes the next
exclusive `before` cursor. For a resumable export, process one page at a time with
`max_pages: 1`. After every entry on the page has been processed successfully, save the
page's lowest ID as the completed-page cursor for that currency. The last yielded entry
can have a higher ID than the page minimum.

Resume with the saved completed-page cursor as `before`. If processing stopped partway
through a page, keep the previous completed-page cursor (or reuse the original `before`,
including `nil`, if no page was completed) and deduplicate replayed entries by ID for that
currency. For example, if a page yields IDs 90 and 95 in that order and only 90 was
processed, replay the page, skip 90, process 95, and then save 90 as the cursor. Use
`after` to set an exclusive lower bound and keep the same filters when resuming.

```ruby
require 'bitflyer'

private_client = Bitflyer.http_private_client('YOUR_API_KEY', 'YOUR_API_SECRET')
currency_code = 'JPY'
# These export helpers use your application's durable storage.
completed_page_cursor = load_completed_page_cursor(currency_code)
page = private_client.each_balance_history(
  currency_code: currency_code, before: completed_page_cursor, count: 50, max_pages: 1
).to_a

page.each { |entry| export_entry_once(currency_code, entry) } # Deduplicate by entry ID.
page_minimum_id = page.map { |entry| entry.fetch('id') }.min
save_completed_page_cursor(currency_code, page_minimum_id) if page_minimum_id
```

Omit the block to get an enumerator. `max_pages` defaults to 10 and accepts 0 to skip fetching.
Iteration stops when the budget is reached, a page is empty, the cursor stops moving backward,
or the caller stops consuming entries. As with execution history, the iterator skips any
request when no integer ID fits strictly between `after` and `before`. Request errors
propagate to the caller.

#### History page errors

On `master`, `each_execution` and `each_balance_history` validate each page
before yielding its first record. If validation fails, keep the cursor from
the last completed page. Records from earlier pages have already been yielded.

| Page content | Exception |
| --- | --- |
| The response is not an array | `TypeError` |
| A record is not a JSON object or lacks the `id` key | `Bitflyer::HTTP::InvalidHistoryIdError` |
| An ID is `null` | `Bitflyer::HTTP::NullHistoryIdError` |
| An ID has any other non-integer value | `Bitflyer::HTTP::InvalidHistoryIdError` |

For a page of integer IDs, if all IDs are at or above the current `before`
cursor, iteration stops without yielding the page. Otherwise, any ID at or
above `before` or at or below `after` raises
`Bitflyer::HTTP::HistoryIdRangeError`.

#### Export account history as CSV

**Requires master**. Use `bitflyer-export` to stream private executions or balance history to CSV.
See the [CSV export guide](docs/private-http.md#export-account-history-as-csv) for commands and resume options.

### Realtime API

#### Public events

Accessor format is like `{event_name}_{product_code}`.
You can set lambda to get realtime events.

`{event_name}` and `{product_code}` are defined in [channels.rb](./lib/bitflyer/realtime/channels.rb).

#### Record live executions

**Requires master** for `bitflyer-record-executions`. Capture public executions
for one product as newline-delimited JSON without API credentials. See
[the recorder guide](docs/realtime.md#record-live-executions) for capture and OHLCV examples.

#### Live order book

**Requires master** for `order_book`, `release_order_book`, and `shutdown`.

Use `order_book` to track a product's snapshot and delta channels on the realtime client.
Repeated calls for a tracked product return the same read-only handle. The subscriptions
can coexist with raw board callbacks.
Call `order_book` again for the same product to retry any rejected or timed-out feed
on the current connection. Existing raw callbacks are preserved.
Registering a different product whose snapshot or delta channel is already managed
by an order book raises `ArgumentError`.

Call `client.release_order_book(product_code: 'BTC_JPY')` when a product leaves the watchlist.
The released handle becomes unavailable, and the client removes the book's snapshot and
delta feed registrations. Each feed stays subscribed if you explicitly registered it with
`subscribe`, with or without a block. Releasing an untracked product has no effect.
Calling `order_book` again returns a new handle that waits for a fresh snapshot.

To stop receiving both feeds, release the book and call `unsubscribe` for each feed to
remove any explicit registrations:

```ruby
client.release_order_book(product_code: 'BTC_JPY')
client.unsubscribe(:lightning_board_snapshot_BTC_JPY)
client.unsubscribe(:lightning_board_BTC_JPY)
```

```ruby
client = Bitflyer.realtime_client
book = client.order_book(product_code: 'BTC_JPY')

begin
  loop do
    if (top = book.top_of_book)
      p [top.best_bid&.price, top.best_ask&.price, top.spread]
    else
      puts 'Waiting for an order book snapshot'
    end
    sleep 1
  end
ensure
  client.shutdown
end
```

`book.ready?` reports whether the book has a valid snapshot and the server has acknowledged
the delta subscription on the current connection. The book ignores snapshots received before
the client starts sending the delta subscription. If an acknowledged snapshot feed delivers
a snapshot while the client awaits the delta acknowledgment, the client applies subsequent
deltas in arrival order and exposes the resulting book when the acknowledgment arrives.
`book.top_of_book` returns an immutable view of the best bid and ask from the same book state
without copying or sorting the full depth. Each best level has a `price` and `size`, and is
`nil` when its side is empty. `spread` is the best ask price minus the best bid price when
both exist, and `nil` otherwise.

`book.current` returns an immutable full-depth view with frozen `bids` (highest price first)
and `asks` (lowest price first), along with the same best-level and spread accessors.
Both methods return `nil` before the first snapshot, after shutdown, and while waiting
for a fresh snapshot after a disconnect, a rejected or timed-out feed subscription,
an event on either board channel with no payload, or a delta that fails to apply.
Call `order_book` again to retry a failed feed subscription
on the same handle. The book ignores deltas while waiting for a fresh snapshot. Raw board
callbacks still receive decoded messages in arrival order when a book update fails. Views
already read stay unchanged as new messages arrive.

Integer prices and sizes may use up to 64 bits (maximum `2**64 - 1`). A snapshot or delta
with a larger integer or a non-finite or negative price or size invalidates the book until
a valid snapshot arrives. Zero-price levels are ignored, and a zero size removes the level at its price.
Within a snapshot or delta, the last entry for each price determines its final size.
Each side retains at most 5,000 price levels. A message whose resulting depth would exceed
that limit invalidates the book until a valid snapshot arrives.

See the [snapshot](https://bf-lightning-api.readme.io/docs/realtime-board-snapshot) and
[delta](https://bf-lightning-api.readme.io/docs/realtime-board) channel documentation.

#### Private events

To subscribe to the private `child_order_events` and `parent_order_events`, pass your API key and secret when creating the `realtime_client`.
Private callbacks start receiving events after authentication succeeds and the server acknowledges
their subscription on the current connection. Both steps are required again after reconnection.

#### Connection status monitoring

The `ready` callback signals that connection setup is complete. After optional
authentication, the client takes the list of eligible channels registered at
that point and waits for the server to acknowledge those subscriptions. If
the list is empty, setup can finish immediately.

A channel added while those acknowledgments are pending counts as a runtime
subscription. It can still be pending when `ready` runs, and its acknowledgment
does not trigger another `ready`. Use `subscription_failed` to monitor
[watchlist changes](#update-a-watchlist). If the server rejects a setup
subscription, `subscription_failed` receives the channel name as a symbol and
the server error. That setup skips `ready`.

If the connection is lost, the client invalidates the session and delivers
`disconnected` on a separate thread. Automatic reconnection can proceed while
that callback runs. On reconnect, the client repeats setup with the currently
registered channels and calls `ready` again when setup succeeds.

During an outage, retry delays increase exponentially, with jitter and a 30-second cap. The retry delay resets once the server acknowledges all remaining setup subscriptions,
including any rejected setup channels that are retried successfully on the same connection.
If setup finishes before registration, assigning `ready` delivers the pending notification synchronously, once per connection.
If any setup subscription acknowledgment is missing when the 10-second deadline is reached, the client closes the connection and retries the registered subscriptions on a new connection. Acknowledgments at or after the deadline cannot make the connection ready.
Canceling a channel subscription before the deadline can let setup finish if no other setup
acknowledgments are pending. At or after the deadline, canceling a channel subscription while setup
acknowledgments are still pending closes the connection, even if the timeout monitor has yet to run.
This also applies when releasing an order book cancels its feed subscriptions.

Inbound WebSocket messages are limited to 1 MiB (1,048,576 bytes) across all fragments.
The WebSocket driver rejects oversized messages before Socket.IO parsing or JSON decoding.
The client reports the error to `disconnected` and reconnects if automatic reconnection is enabled.

Each WebSocket write has a 10-second deadline. If a write on an established connection times out or detects a reset, the client reports the error to `disconnected` and replays registered subscriptions after reconnecting.
On a write timeout, the client closes the TCP connection immediately and discards pending TLS data.

Each realtime connection attempt has a 10-second deadline for TCP and TLS establishment. If that deadline expires, the client closes the connection and retries automatically.

The client gives the Socket.IO setup packet and the authentication response separate
10-second deadlines, independent of heartbeat activity. The setup deadline starts when
the WebSocket opens. The authentication deadline starts when the client accepts the setup
packet and includes any time the request spends in the outbound WebSocket queue. The
WebSocket writer sends the authentication request while the reader continues processing
frames. If either deadline expires, the client closes the connection and retries.
The client treats comments outside JSON strings as malformed JSON in setup packets,
subscription acknowledgments, and events. A malformed subscription acknowledgment
leaves the subscription pending until a valid acknowledgment arrives.
The client ignores invalid Socket.IO setup packets and keeps waiting for a valid packet until the setup deadline.
The inclusive limits are 120,000 milliseconds for `pingInterval` and 60,000 milliseconds
for `pingTimeout`. Omitted values still default to 25,000 and 60,000 milliseconds, respectively.
The two timers give a silent connection at most 180 seconds before the heartbeat
expires. Under normal scheduling, allow up to two additional seconds for monitor
polling, plus the time to write the ping.

A `StandardError` raised by `disconnected` is reported to standard error. Automatic reconnection continues when enabled.
Each client runs one asynchronous `disconnected` callback at a time and retains at most one pending
notification. A new notification replaces any pending one while the worker is busy.

If the server rejects authentication or the authentication acknowledgment contains malformed
JSON or invalid Unicode, the client closes the connection, passes a `RuntimeError` with the response to
`disconnected`, and stops automatic reconnection. To retry, call `shutdown` and create a new
realtime client.
If authentication fails before callback registration, assigning `disconnected` delivers the
pending error synchronously, once.

Call `client.shutdown` when you finish using a realtime client. It stops automatic reconnection, closes the connection, and stops the monitoring thread. You can call it more than once, including from a `ready` or subscription callback.
Concurrent calls wait for the connection to close.
Market data callbacks and `subscription_failed` notifications run serially on a separate thread,
so a slow callback does not block heartbeat processing. When an incoming frame or an unsubscribe
completes setup, any registered `ready` callback runs on that same thread.
The queue holds up to 1,024 pending market data callbacks and, independently, up to
1,024 pending `subscription_failed` notifications. Each has its own 8 MiB (8,388,608 bytes)
pending payload budget, measured as the sum of the compact JSON byte lengths of the market
data messages or subscription errors, respectively. The client drops a new entry if its
count limit has already been reached or if adding it would exceed its byte budget.
Dequeuing or discarding an entry frees its capacity. The limits exclude the running callback.
If the callback thread cannot start, the client drops the incoming notification without
using queue capacity and retries thread creation on the next notification.
Pending entries run in the order they were queued, including `ready` notifications.
If a callback exits the worker with `Thread.exit`, a new worker delivers pending and future callbacks.
If an event callback or a `ready` callback (including one delivered synchronously) raises
a `StandardError`, a separate worker attempts to write a fixed
diagnostic to standard output while callback delivery continues. All realtime clients share
one diagnostic writer, and new diagnostics are dropped while a write is in progress.
The frame reader discards event payloads with malformed JSON and skips failed order-book
updates without writing error diagnostics. A failed update invalidates the book until a valid
snapshot arrives, and any registered raw callback still receives the original message.
Disconnecting or shutting down discards pending callbacks from that connection and allows any
callback already running to finish.

The realtime client's `websocket_client` reference and the WebSocket client's transport reference
(`websocket_client`) are read-only. The realtime lifecycle manages connection replacement.
Use the transport's `on` method to observe `:open`, `:message`, or `:close` after the
client handles the event. Registering again for the same event replaces its observer
for future notifications.
Each realtime client uses one worker for `:open` and `:message` across reconnects.
The worker waits between messages and delivers notifications in order after internal
handling. The shared queue holds up to 16 pending notifications in addition to the one
being delivered. When the queue is full, the client drops new notifications and continues
handling frames.
Disconnecting discards pending notifications from that connection and allows the running
observer to finish. Shutdown releases the idle worker. Internal handling, automatic
reconnection, and the `:close` observer can proceed while an `:open` or `:message`
observer is running.
Each realtime client shares one `:close` observer worker across reconnects. While that
worker is busy, it holds at most one pending `:close` notification. A new close with a
registered observer replaces any pending notification.
If an observer raises a `StandardError`, the transport ignores it and continues processing frames while connected.
A close observer receives the error, or `nil` when the connection closes without an error.

#### Examples

**Requires master** for `shutdown`. Run either example as a script in a
terminal. The callbacks run in the background, so the script waits for
you to press Enter before closing the connection.

Watch public BTC/JPY tickers and executions without credentials:

```ruby
require 'bitflyer'

client = Bitflyer.realtime_client
begin
  client.ticker_btc_jpy = ->(ticker) { p ticker }
  client.executions_btc_jpy = ->(executions) { p executions }
  puts 'Press Enter to stop.'
  $stdin.gets
ensure
  client.shutdown
end
```

To also watch private order events, set the environment variables from
[Configuration](#configuration). This example prints account activity
alongside public market data.

```ruby
require 'bitflyer'

client = Bitflyer.realtime_client(ENV.fetch('BITFLYER_API_KEY'), ENV.fetch('BITFLYER_API_SECRET'))
begin
  client.child_order_events = ->(events) { p events }
  client.parent_order_events = ->(events) { p events }
  client.ticker_btc_jpy = ->(ticker) { p ticker }
  client.executions_btc_jpy = ->(executions) { p executions }
  puts 'Press Enter to stop.'
  $stdin.gets
ensure
  client.shutdown
end
```

#### Update a watchlist

**Requires master** for `subscribe` and `unsubscribe`.

To update a watchlist on the same connection, pass the full Socket.IO channel name
as a positional argument to the realtime client's `subscribe` and `unsubscribe` methods.
A second callback for the same channel replaces the
previous callback. Unsubscribing discards pending market data and `subscription_failed`
notifications for that subscription, immediately freeing their queue space. Any callback
already running can finish. Unsubscribing also removes the channel from the subscriptions
restored on reconnect.

For runtime subscriptions, `subscription_failed` reports server rejections and acknowledgment
timeouts. The 10-second acknowledgment deadline starts when the writer begins
sending the request. The next connection check after the deadline reports the
timeout if the acknowledgment is still pending. Other subscriptions stay active.
Private subscriptions require an authenticated connection. On an unauthenticated
connection, `subscription_failed` receives the private channel and an explanation,
while `ready` still follows acknowledgment of the public setup subscriptions.
Call `subscribe` again to retry a failed channel on the same connection.
An acknowledged or pending subscription is reused when its callback changes.

On an active session, a subscription change that would grow the command queue or the pending
subscription acknowledgments beyond 1,024 entries raises
`Bitflyer::Realtime::SubscriptionCapacityError`. The client leaves the registration unchanged,
so the caller can retry when space becomes available. Connection setup replays registrations
already accepted by the client, including those made before connecting.

The WebSocket client's `channel_names` and `channel_callbacks` return frozen snapshots
of the registered channels and their user callbacks, respectively. Both clients
accept `subscribe` without a block, which stores `nil` for the channel in
`channel_callbacks`. `channel_names` also includes channels managed by
`order_book`. Use `subscribe` to add an explicit registration and `unsubscribe` to
remove it. A feed still in use by an order book stays subscribed.
When calling these methods directly on `WebSocketClient`, pass the channel as a
`Symbol` with the `channel_name:` keyword.

Run this example in a terminal. Wait for BTC/JPY and ETH/JPY tickers, then
press Enter to replace BTC/JPY with XRP/JPY while keeping ETH/JPY active.
Press Enter again to stop.

```ruby
require 'bitflyer'

client = Bitflyer.realtime_client
watchlist = []

update_watchlist = lambda do |product_codes|
  (watchlist - product_codes).each do |code|
    client.unsubscribe(:"lightning_ticker_#{code}")
  end
  (product_codes - watchlist).each do |code|
    client.subscribe(:"lightning_ticker_#{code}") { |ticker| p [code, ticker] }
  end
  watchlist = product_codes
end

begin
  update_watchlist.call(%w[BTC_JPY ETH_JPY])
  puts 'Press Enter to switch from BTC_JPY to XRP_JPY.'
  $stdin.gets
  update_watchlist.call(%w[ETH_JPY XRP_JPY])
  puts 'Press Enter to stop.'
  $stdin.gets
ensure
  client.shutdown
end
```

#### Monitor connection status

**Requires master**. Run this example in a terminal to monitor a public
BTC/JPY ticker subscription without printing every tick. The `ready` callback
reports connection setup. If you subscribe after setup, the server can still
reject the subscription. Press Enter to stop monitoring.

```ruby
require 'bitflyer'

client = Bitflyer.realtime_client
begin
  client.ready = -> { puts 'Connection setup complete' }
  client.disconnected = ->(error) { warn "Disconnected: #{error.inspect}" }
  client.subscription_failed = ->(channel, error) { warn "#{channel}: #{error}" }
  client.subscribe('lightning_ticker_BTC_JPY')
  puts 'Press Enter to stop monitoring.'
  $stdin.gets
ensure
  client.shutdown
end
```

### Type signatures

The gem ships [RBS](https://github.com/ruby/rbs) signatures in `sig/`, so [Steep](https://github.com/soutaro/steep) and other RBS-based tools
can check code that uses it. API responses are typed as `untyped`.

In your project's `Steepfile`, add these standard-library signatures to the target that uses bitflyer:

```ruby
library 'uri', 'net-http', 'forwardable', 'openssl', 'timeout'
```

To validate the public signatures from a bitflyer checkout, run this from the repository root with
RBS installed. For an installed gem, replace `sig` with the path to the gem's `sig` directory.

```sh
rbs -I sig -r uri -r net-http -r forwardable -r openssl -r timeout validate
```

To type check the gem itself:

```sh
bundle config set --local with typecheck
bundle install
bundle exec rake steep
```

After changing the realtime channel list, regenerate the callback setter signatures with
`ruby script/generate_realtime_signatures.rb`. CI checks that the shipped declarations are up to date.


## Contributing

Bug reports and pull requests are welcome on GitHub. See the [contributing guide](CONTRIBUTING.md) for setup and checks. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [Contributor Covenant](http://contributor-covenant.org) code of conduct.

See the [changelog](CHANGELOG.md) for notable changes per release.


## License

The gem is available as open source under the terms of the [MIT License](http://opensource.org/licenses/MIT).


## Contributors ✨

Thanks goes to these wonderful people ([emoji key](https://allcontributors.org/docs/en/emoji-key)):

<!-- ALL-CONTRIBUTORS-LIST:START - Do not remove or modify this section -->
<!-- prettier-ignore-start -->
<!-- markdownlint-disable -->
<table>
  <tr>
    <td align="center"><a href="https://github.com/yemartin"><img src="https://avatars.githubusercontent.com/u/139002?v=4?s=100" width="100px;" alt=""/><br /><sub><b>Yves-Eric Martin</b></sub></a><br /><a href="https://github.com/bitflyer-tools/bitflyer/commits?author=yemartin" title="Code">💻</a></td>
    <td align="center"><a href="http://blog.unhappychoice.com"><img src="https://avatars.githubusercontent.com/u/5608948?v=4?s=100" width="100px;" alt=""/><br /><sub><b>Yuji Ueki</b></sub></a><br /><a href="https://github.com/bitflyer-tools/bitflyer/commits?author=unhappychoice" title="Code">💻</a></td>
    <td align="center"><a href="https://github.com/fkshom"><img src="https://avatars.githubusercontent.com/u/1889118?v=4?s=100" width="100px;" alt=""/><br /><sub><b>Shoma FUKUDA</b></sub></a><br /><a href="https://github.com/bitflyer-tools/bitflyer/commits?author=fkshom" title="Code">💻</a></td>
    <td align="center"><a href="http://shidetake.com"><img src="https://avatars.githubusercontent.com/u/1559558?v=4?s=100" width="100px;" alt=""/><br /><sub><b>shidetake</b></sub></a><br /><a href="https://github.com/bitflyer-tools/bitflyer/commits?author=shidetake" title="Code">💻</a></td>
  </tr>
</table>

<!-- markdownlint-restore -->
<!-- prettier-ignore-end -->

<!-- ALL-CONTRIBUTORS-LIST:END -->

This project follows the [all-contributors](https://github.com/all-contributors/allcontributors.org) specification. Contributions of any kind welcome!

## Author

[@unhappychoice](https://unhappychoice.com)

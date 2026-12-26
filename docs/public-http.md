---
layout: default
title: Public HTTP API
---

# Public HTTP API

This guide describes `master`. For the published gem (2.1.0), see the
[v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md).

Create a client with `Bitflyer.http_public_client` to make requests without
API credentials. For a runnable example, see [Getting started](getting-started.md).

| Method | Keyword arguments | Result |
| --- | --- | --- |
| `markets` | None | Available markets and their product codes. |
| `health` | `product_code: nil` | Exchange health. |
| `board` | `product_code: 'BTC_JPY'` | Order book snapshot. |
| `board_state` | `product_code: 'BTC_JPY'` | Order book health and state. |
| `ticker` | `product_code: 'BTC_JPY'` | Latest ticker data. |
| `executions` | `product_code: 'BTC_JPY'`, `count: nil`, `before: nil`, `after: nil` | One page of executions. |
| `each_execution` | Same as `executions`, plus `max_pages: 10` | Yields executions across pages, or returns an enumerator when called without a block. |
| `funding_rate` | Required `product_code:` | Current Crypto CFD funding rate and next settlement time. |
| `funding_rate_history` | Required `product_code:`, optional `from: nil`, `to: nil`, `count: nil` | One page of historical Crypto CFD funding rates. |
| `chats` | `from_date:` defaults to five days before the call | Chat messages since the supplied date. |

Optional query parameters set to `nil` are omitted from the request. For
execution history, `before` and `after` are exclusive execution ID bounds.
`each_execution` uses the lowest ID from each page as the next `before`
cursor. Each ID must be an integer.
Before yielding any rows from a page, the iterator raises
`Bitflyer::HTTP::NullHistoryIdError` for a null ID or
`Bitflyer::HTTP::InvalidHistoryIdError` for a non-object record, a missing ID,
or any other non-integer ID.
If the lowest ID is at or above `before`, iteration stops. Otherwise, any ID
at or above `before` or at or below `after` raises `Bitflyer::HTTP::HistoryIdRangeError`
before the iterator yields any rows from that page.
Set `max_pages: 0` to skip all requests.
For funding rate history, pass `from` and `to` as UTC timestamp strings.

Call `client.close` to release the client's HTTPS connection. A later
request on the same client opens a new connection. See
[Troubleshooting](troubleshooting.md) for HTTP response errors and
pagination issues.

## Build OHLCV candles from executions

`Bitflyer::MarketData.ohlcv` accepts a finite enumerable of public execution
hashes for one product, including saved records loaded from JSON. Each record
uses the string keys `id`, `exec_date`, `price`, and `size`.
For both API responses and saved records, each execution ID must be an
integer and each price must be an integer or a finite float. Use unquoted
JSON numbers for IDs and prices in saved records. Unsupported IDs or prices
raise `ArgumentError` before the execution is added to a candle.

```ruby
client = Bitflyer.http_public_client
begin
  executions = client.each_execution(product_code: 'BTC_JPY', max_pages: 3)
  candles = Bitflyer::MarketData.ohlcv(executions, interval: 60)
  candles.each { |candle| p candle }
ensure
  client.close
end
```

Use a positive integer interval in seconds. The helper returns hashes with
`:start` (a UTC `Time`), `:open`, `:high`, `:low`, and `:close` (integers
or finite floats), and `:volume` (the total execution size as a Float).
Buckets start at multiples of the interval from the Unix epoch. A trade at
the end of one bucket belongs to the next. Timestamps without an offset are
interpreted as UTC. Execution timestamps raise `ArgumentError` if the supplied
calendar date or clock time is invalid, the timezone offset minutes exceed 59,
the timestamp exceeds 64 bytes, or the fractional seconds exceed nine digits.
Seconds must be between 00 and 59. Hour 24 is allowed only at exact midnight
(`24:00:00` with an optional all-zero fraction). Open and close follow
execution timestamps, with lower execution IDs first when timestamps tie.

Execution sizes accept integers, finite floats, and decimal strings with an
optional sign and scientific exponent. Decimal representations may use up to
320 bytes, 309 mantissa digits, and an exponent from -324 to 324. The helper
adds sizes exactly in decimal arithmetic and converts each total to a Float.
Out-of-range sizes and totals that convert to a nonfinite Float raise
`ArgumentError`.

Candles are returned from oldest to newest. Intervals with no supplied
trades are omitted. Each candle summarizes only the records you supply.
The first and last candles may be partial if the sample is limited by a
page budget or starts or ends within a bucket.

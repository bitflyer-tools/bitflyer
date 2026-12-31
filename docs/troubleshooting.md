---
layout: default
title: Troubleshooting
---

# Troubleshooting

This guide describes `master`. For the published gem (2.1.0), see the
[v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md).

## Why does a documented method raise `NoMethodError`?

The published gem and the current `master` checkout both report
`Bitflyer::VERSION` as `2.1.0`. Methods added after the release, such as
`board_state`, are only available from source. To check which code your
script loaded, add these lines just after `require 'bitflyer'`:

```ruby
puts Bitflyer.method(:http_public_client).source_location.first
puts Bitflyer.http_public_client.respond_to?(:board_state)
```

The first line prints the path to `lib/bitflyer.rb`. The second prints
`false` for the published gem and `true` for the current checkout without
making an HTTP request. If you see `false`, use the
[v2.1.0 examples](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md)
or [run the example from a source checkout](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#run-examples-from-source)
with `bundle exec ruby` from the repository root.

## An HTTP request raises `Bitflyer::HTTP::ResponseError`

Read `error.status` for the HTTP status code and `error.body` for the raw
response from bitFlyer. For a failed private request, try the
[public market walkthrough](getting-started.md) to check whether public
requests work without credentials.

## An HTTP request raises `Net::HTTPBadResponse`

Check the exception message to identify which part of the response the
client rejected:

| Message | What to check |
| --- | --- |
| `Invalid Content-Length` or `Conflicting Content-Length values` | Each length must contain only decimal digits apart from surrounding spaces or tabs. Repeated lengths must agree numerically. |
| `Unsupported Transfer-Encoding` | If present, the header must specify `chunked` alone. A list such as `gzip, chunked` is rejected. |
| `Unsupported Content-Encoding` | Check for unsupported encodings such as `br`, multiple encodings, or a compressed response with a `Content-Range` header. |

The client closes the connection after these errors. If the problem recurs
through a proxy, check whether it rewrites these headers. To test a direct
connection, add `api.bitflyer.jp` to `no_proxy` and run the
[public market walkthrough](getting-started.md) in a new process.

## An HTTP proxy rejects CONNECT with 407

If an HTTPS request through an HTTP proxy raises `Net::HTTPClientException`,
check whether `error.response.code == "407"`. This status means the proxy
requires authentication and rejected CONNECT before the client reached bitFlyer.
Check the configured proxy credentials.

## An HTTP request raises `Bitflyer::HTTP::RequestTimeoutError`

Each request has a 30-second deadline. This includes time spent waiting for
another request on the same client, opening the connection, reading the full
response, and any GET retry. If concurrent requests are waiting on one client,
use a separate client per worker so each has its own connection.

If the deadline expires while a request is using the connection, the next
request opens a new connection automatically. After a timed-out order
submission, [check your orders](private-http.md#orders-and-trading) before
submitting it again. bitFlyer may have received the request before the client
timed out reading the response.

## An HTTP response exceeds a size limit

The public and private HTTP clients enforce these limits on `master`:

| Error | Limit |
| --- | --- |
| `Bitflyer::HTTP::ResponseTooLargeError` | 10 MiB for the response body, measured after decompression when the client decompresses it. |
| `Bitflyer::HTTP::ResponseHeadersTooLargeError` | 64 KiB for status lines and headers, including informational responses. The proxy CONNECT exchange has its own 64 KiB limit. |
| `Bitflyer::HTTP::ResponseChunkMetadataTooLargeError` | 64 KiB combined for chunk-size lines (including extensions) and trailers. |

The client discards the response and opens a new connection on the next
request. If a history response exceeds the body limit, request fewer records
per page with `count:`. If a header or chunk metadata error recurs through a
proxy, check whether the proxy is adding headers or rewriting chunk framing.

## Execution history stops sooner than expected

`each_execution` fetches up to 10 pages per traversal by default. Pass a larger
`max_pages` to increase the page fetch limit. Each page fetch can make a second
HTTP attempt if the GET is retried, so `max_pages: 1` allows one page fetch and
up to two HTTP attempts. Use a non-negative integer. Set `max_pages: 0` to skip
fetching. If the enumerator reaches an empty page or the cursor stops moving
backward, raising the page limit has no effect.
See [Stream execution history](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#stream-execution-history) for
cursor examples and the public endpoint's history limit.

## Realtime authentication fails

Set the [`disconnected` callback](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#connection-status-monitoring)
to inspect the authentication error. If bitFlyer rejects authentication or
the authentication acknowledgment contains malformed JSON or invalid Unicode
(such as an unpaired surrogate), the client closes the connection, calls
`disconnected` with a `RuntimeError`, and stops reconnecting.
For example, the frame `430[` produces `Authentication failed: [`.

Check the API key and secret if bitFlyer rejects your credentials. A malformed
acknowledgment alone does not mean the credentials are incorrect. In either case, call
`shutdown` and create a new realtime client to retry.

If no acknowledgment arrives within 10 seconds, the client closes the
connection and retries automatically. Malformed JSON in an event payload
only causes the client to discard that event.

## Why are realtime events missing while the client stays connected?

The client runs market data callbacks one at a time across all channels.
A slow callback can fill the queue while the client continues reading
messages. The client drops a new callback if adding it would exceed 1,024
pending callbacks or 8 MiB of pending market data measured as compact JSON.

Check for drops periodically from your application's main loop:

```ruby
warn 'Realtime events may be missing' if client.take_callback_overflow
```

Reading the flag clears it. A `true` result means at least one callback was
dropped since the last check, even if the client has since reconnected.
The flag does not identify the channel or count the drops.

Move slow work such as file writes out of callbacks and
[unsubscribe](realtime.md#register-and-remove-callbacks) from channels you
no longer need. If you record executions, compare the IDs you saved with
[public execution history](public-http.md) to check for missing trades.

## The realtime order book returns `nil` after a disconnect

`book.current` returns `nil` while the client waits for a fresh snapshot.
Handle `nil` before reading bids, asks, or the spread. Keep using the same
book while the client reconnects and restores its subscriptions. See
[Live order book](https://github.com/bitflyer-tools/bitflyer/blob/master/README.md#live-order-book) for an example.

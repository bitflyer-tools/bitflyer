---
layout: default
title: Architecture
---

# Architecture

This guide describes `master`. For the published gem (2.1.0), see the
[v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md).

Start with [`lib/bitflyer.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer.rb). It exposes the three client
factories and shows how callers enter the HTTP and realtime APIs.

HTTP and realtime clients share a JSON parser that rejects unpaired Unicode
surrogates in strings and object keys. HTTP preserves the original response
body. Realtime ignores malformed setup and event packets before changing
session state, updating order books, or dispatching callbacks.

## HTTP requests

The [public client](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/http/public.rb) and
[private client](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/http/private.rb) map Ruby methods and keyword
arguments to API paths and request parameters. Each client delegates requests
to its own `HTTP::Connection` in [`http.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/http.rb). The
connection manages the HTTPS session, signs requests when credentials are
present, and handles response parsing and HTTP errors. Both clients also use
`HTTP::IdPagination` in the same file to paginate `each_execution` and the private client's
`each_balance_history`.

For endpoint changes, start with the client method and its matching specs in
[`spec/bitflyer/http/`](https://github.com/bitflyer-tools/bitflyer/tree/master/spec/bitflyer/http). For shared request or response
behavior, start with [`spec/bitflyer/http_spec.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/spec/bitflyer/http_spec.rb).

## Realtime events

[`Realtime::Client`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/client.rb) builds callback setters
from the [channel list](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/channels.rb) and delegates
subscriptions to [`WebSocketClient`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/websocket.rb).
`WebSocketClient` wires together the realtime collaborators:

- [Socket.IO session](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/socket_io_session.rb) decodes
  packets and authorizes subscription replay after setup and, when credentials
  are configured, successful authentication. Earlier calls to
  `WebSocketClient#subscribe_channels` have no effect. The authentication timeout starts
  when setup is accepted, including time in the outbound queue. The session
  ignores authentication acknowledgments until the transport starts writing the request.
- [Connection lifecycle](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/connection_lifecycle.rb)
  manages connection attempts, shutdown, and retry backoff. Its
  [transport](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/transport.rb) manages the TLS socket
  and uses `websocket-driver` for the WebSocket handshake and frames.
- With `debug: true`, a separate worker writes diagnostic messages to stdout.
  The client drops new messages when the queue is full and discards pending messages on shutdown.
- [Heartbeat](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/heartbeat.rb) tracks ping writes and
  pong deadlines. It ignores pongs while a ping waits for the writer and accepts replies during the write.
  If a ping worker cannot start, the monitor still checks pong and subscription deadlines and retries on the next tick.
  A pong received at or after its deadline leaves the timeout pending so the monitor can close the transport.
- [Subscription registry](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/subscription_registry.rb)
  tracks callbacks and schedules the writer.
  [Pending subscriptions](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/pending_subscriptions.rb)
  tracks acknowledgment deadlines. The
  [command queue](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/subscription_command_queue.rb)
  preserves FIFO order and checks batch capacity after accounting for canceled commands. The
  [subscription session](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/subscription_session.rb)
  coordinates subscriptions, readiness, and routing for the active transport.
- [Callback dispatcher](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/callback_dispatcher.rb)
  delivers queued events and disconnect notifications on separate workers.
  Disconnect callbacks and transport close observers each use an independent
  [notification worker](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/latest_notification_worker.rb).
  If a worker cannot start, it drops that notification and tries again on the next dispatch.
  The [callback queue](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/callback_queue.rb)
  preserves delivery order, indexes pending entries by channel, and tracks count
  and byte limits separately for market data and subscription failures.
- [Order book feeds](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/order_book_feeds.rb) register
  books and route snapshots and deltas.

Operations that need both locks acquire the lifecycle lock before the
subscription lock. Transport replacement resets the session and clears
queued callbacks while both locks are held. Writes and user callbacks
run outside those locks.

The WebSocket reader queues initial subscriptions for a session-specific
writer. The transport serializes socket writes separately from WebSocket
frame parsing so the reader can process acknowledgments and events during
replay. Each flush writes only the frames queued when the batch starts,
in FIFO order. Replies queued during the flush wait for the next batch,
giving subscriptions and heartbeats a chance to acquire the write lock.
Readiness still waits for every required subscription acknowledgment.

For changes to subscriptions or connection behavior, start with the relevant
specs in [`spec/bitflyer/realtime/`](https://github.com/bitflyer-tools/bitflyer/tree/master/spec/bitflyer/realtime).

### Live order book

`WebSocketClient#order_book` returns a read-only
[`OrderBook::Handle`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/order_book.rb)
with `ready?` and immutable `current` and `top_of_book` views. The internal order book
merges snapshot and delta messages under a mutex. Each side tracks its best price with a
[`PriceIndex`](https://github.com/bitflyer-tools/bitflyer/blob/master/lib/bitflyer/realtime/order_book/price_index.rb), a binary
heap kept in lockstep with that side's price-to-level `Hash` so the best
price is always the heap root instead of a linear scan.

For order book changes, start with
[`spec/bitflyer/realtime/order_book_spec.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/spec/bitflyer/realtime/order_book_spec.rb)
and [`spec/bitflyer/realtime/order_book/price_index_spec.rb`](https://github.com/bitflyer-tools/bitflyer/blob/master/spec/bitflyer/realtime/order_book/price_index_spec.rb).

## Type signatures

The gem ships RBS declarations from [`sig/`](https://github.com/bitflyer-tools/bitflyer/tree/master/sig). Steep also reads
[`sig-private/`](https://github.com/bitflyer-tools/bitflyer/tree/master/sig-private) when checking the library. When changing the
channel list, run `ruby script/generate_realtime_signatures.rb` to regenerate
the callback setter declarations.

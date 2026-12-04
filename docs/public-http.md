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
cursor. Set `max_pages: 0` to skip all requests. For funding rate history,
pass `from` and `to` as UTC timestamp strings.

Call `client.close` to release the client's HTTPS connection. A later
request on the same client opens a new connection. See
[Troubleshooting](troubleshooting.md) for HTTP response errors and
pagination issues.

---
layout: default
title: Private HTTP API
---

# Private HTTP API

This guide describes `master`. For the published gem (2.1.0), see the
[v2.1.0 README](https://github.com/bitflyer-tools/bitflyer/blob/v2.1.0/README.md).

Create a client with `Bitflyer.http_private_client(key, secret)`. The API key
must have permission for the endpoint you call. Use `permissions` to inspect
the permissions granted to the key. Call `client.close` to release the HTTPS
connection when you are done.

By default, the client decodes JSON integers as `Integer` and decimals as
`Float`. To customize decimal decoding for one client, pass `decimal_class:`
to `Bitflyer.http_private_client`. The client forwards it to `JSON.parse`.

In the tables, **pagination** means the optional keywords `count`, `before`,
and `after`, all defaulting to `nil`. `before` and `after` are exclusive record
ID bounds. Other optional keywords default to `nil` unless shown otherwise.
The client omits query parameters whose value is `nil`.

## Account and funding

| Method | Keyword arguments | Result |
| --- | --- | --- |
| `permissions` | None | API key permissions. |
| `balance` | None | Account balances. |
| `balance_history` | Pagination, `currency_code` | One page of balance changes. |
| `each_balance_history` | Same as `balance_history`, plus `max_pages: 10` | Streams balance changes across pages. |
| `collateral` | None | Current margin information. |
| `collateral_history` | Pagination | One page of margin changes. |
| `addresses` | None | Crypto deposit addresses. |
| `coin_ins` | Pagination | Crypto deposit history. |
| `coin_outs` | Pagination | Crypto withdrawal history. |
| `bank_accounts` | None | Registered bank accounts. |
| `deposits` | Pagination | Fiat deposit history. |
| `withdrawals` | Pagination, `message_id` | Fiat withdrawal history. |
| `withdraw` | Required `bank_account_id:` and `amount:`, optional `currency_code: 'JPY'` and `code` | Requests a withdrawal to a registered bank account. |

`withdraw` requires an integer or finite float for `amount`. Pass `code` when
two-factor authentication is required. Passing `currency_code: nil` raises
`ArgumentError`.

## Orders and trading

| Method | Keyword arguments | Result |
| --- | --- | --- |
| `child_orders` | `product_code: 'BTC_JPY'`, pagination, `child_order_state`, `parent_order_id`, `child_order_id`, `child_order_acceptance_id` | One page of child orders. Either `before` or `after` excludes active orders, even with `child_order_state: 'ACTIVE'`. |
| `parent_orders` | `product_code: 'BTC_JPY'`, pagination, `parent_order_state` | One page of parent orders. |
| `parent_order` | Exactly one of `parent_order_id:` or `parent_order_acceptance_id:` | Details for one parent order. |
| `executions` | `product_code: 'BTC_JPY'`, pagination, `child_order_id`, `child_order_acceptance_id` | One page of account executions. |
| `each_execution` | Same as `executions`, plus `max_pages: 10` | Streams account executions across pages. |
| `positions` | `product_code: 'FX_BTC_JPY'` | Open positions. |
| `trading_commission` | `product_code: 'BTC_JPY'` | Trading commission rate. |
| `send_child_order` | Required `child_order_type:`, `side:`, and `size:`, optional `product_code: 'BTC_JPY'`, `price`, `minute_to_expire`, and `time_in_force: 'GTC'` | Places a child order. |
| `cancel_child_order` | `product_code: 'BTC_JPY'` and exactly one of `child_order_id:` or `child_order_acceptance_id:` | Requests cancellation of a child order. |
| `send_parent_order` | Required `parameters:`, optional `order_method`, `minute_to_expire`, and `time_in_force: 'GTC'` | Places a parent order. |
| `cancel_parent_order` | `product_code: 'BTC_JPY'` and exactly one of `parent_order_id:` or `parent_order_acceptance_id:` | Requests cancellation of a parent order. |
| `cancel_all_child_orders` | `product_code: 'BTC_JPY'` | Requests cancellation of all child orders for the product. |

To fetch open child orders, omit both cursors and request the `ACTIVE` state.
See the [bitFlyer List Orders API](https://lightning.bitflyer.com/docs?lang=en#list-orders).

```ruby
open_orders = client.child_orders(product_code: 'BTC_JPY', child_order_state: 'ACTIVE')
```

For `send_child_order`, pass `child_order_type` as a string. `LIMIT` orders require `price`.
For `send_parent_order`, pass an array of condition hashes in `parameters`. The default `SIMPLE` method
requires one condition, `IFD` and `OCO` require two, and `IFDOCO` requires three.
Each condition requires `product_code`, `condition_type`, `side`, and `size`.
`LIMIT` and `STOP_LIMIT` also require `price`, `STOP` and `STOP_LIMIT` require
`trigger_price`, and `TRAIL` requires a positive integer `offset`.
Condition keys can be symbols or strings and must be unique after conversion
to strings. Sizes, prices, and trigger prices must be integers or finite floats.
Pass `minute_to_expire` as an integer. Child order placement and all cancellation
methods raise `ArgumentError` if `product_code: nil` is passed explicitly.

Both `send_child_order` and `send_parent_order` send `"GTC"` when you omit
`time_in_force:` and send the supplied value when you pass a string. Pass
`time_in_force: nil` to omit the field from the JSON request body.

Both streaming methods fetch pages on demand and use the lowest ID on each
page as the next exclusive `before` cursor. Each ID must be an integer.
Before yielding any rows from a page, the iterator raises
`Bitflyer::HTTP::NullHistoryIdError` for a null ID or
`Bitflyer::HTTP::InvalidHistoryIdError` for a non-object record, a missing ID,
or any other non-integer ID.
If the lowest ID is at or above `before`, iteration stops. Otherwise, any ID
at or above `before` or at or below `after` raises `Bitflyer::HTTP::HistoryIdRangeError`
before the iterator yields any rows from that page.
Omit the block to get an enumerator.
Set `max_pages: 0` to skip all requests.

See [Troubleshooting](troubleshooting.md) for HTTP errors and authentication problems.

## Export account history as CSV

**Requires master**. Install the gem from source to use `bitflyer-export`, or
run `bundle exec ruby exe/bitflyer-export` from a checkout. Use `-h` or `--help`
without credentials to see usage. Put the dataset first to see only
the options it accepts, for example `bitflyer-export executions --help`.

| Dataset | Required option |
| --- | --- |
| `executions` | `--product-code CODE` (for example, `BTC_JPY`) |
| `balance-history` | `--currency-code CODE` (for example, `JPY`) |

Both datasets accept these optional arguments:

| Option | Accepted values | Effect if omitted |
| --- | --- | --- |
| `--count N` | Positive integer specifying records per page | The API chooses the page size. |
| `--before ID` | Non-negative integer, exclusive upper ID bound | No initial upper bound. |
| `--after ID` | Non-negative integer, exclusive lower ID bound | No lower bound. |
| `--max-pages N` | Non-negative integer limiting the number of pages | Fetch up to 10 pages. |

Set both `BITFLYER_API_KEY` and `BITFLYER_API_SECRET` to nonblank values for
an API key with read access to the chosen endpoint. Credentials and codes that
contain only Unicode whitespace count as blank. With `--max-pages 0`, the
command still requires credentials but writes only the CSV header and makes
no HTTP requests. A successful export can reach its page limit while older
records are still available.

```sh
(
  umask 077
  set -C
  bitflyer-export executions --product-code BTC_JPY --count 100 --max-pages 5 > fills.csv
)
```

```sh
(
  umask 077
  set -C
  bitflyer-export balance-history --currency-code JPY --count 100 --max-pages 5 > balance.csv
)
```

Each example creates a fresh CSV with owner-only read and write permissions
(`0600`). The shell refuses to overwrite an existing file because `set -C`
enables noclobber. The subshell keeps both settings local to the example.
Overwriting an existing CSV with ordinary `>` redirection retains that file's
current permissions.

The command writes a header even if there are no records. Rows follow API response
order. The product for executions and the currency for balance history come from
the command line. Values for `--product-code` and `--currency-code` must start
with a character other than `-` after leading Unicode whitespace. Missing optional
response fields produce empty cells.

Both datasets require each record to be a JSON object with an integer `id`.
If a record fails validation, the command reports the problem on stderr and
exits with status 1 before writing any rows from that page. Rows from earlier
pages remain in the CSV.

Formula-like text from the API or command line gets a leading apostrophe so
spreadsheet imports can treat it as literal text. JSON decimal tokens retain
their original representation, including the sign and trailing fractional zeros.
For example, `-0.00` and `-20.5000` export as written. The exporter converts JSON
integer tokens to Ruby `Integer` values, so both `-0` and `0` export as `0`.

| Dataset | Columns in order |
| --- | --- |
| `executions` | `id,product_code,exec_date,side,price,size,commission,child_order_id,child_order_acceptance_id` |
| `balance-history` | `id,currency_code,trade_date,event_date,product_code,trade_type,price,amount,quantity,commission,balance,order_id` |

Run `bitflyer-export --version` to print the gem version to stdout and exit
with status 0. You can also pass `--version` after `executions` or
`balance-history`. The option takes no arguments. None of these commands
require credentials or create an HTTP client.

Check the exit status before processing a redirected file. The command exits
with 0 on success, 2 for invalid arguments or missing credentials, and 1 for an
export failure. A history response that is not an array also causes an export
failure. Diagnostics go to stderr.

Use the same recovery procedure for `executions` and `balance-history`:

1. You can import complete CSV records from a partial file. Discard any
   unfinished record. A complete record can belong to a partially written page.
2. Advance the saved `--before` cursor to the lowest ID of a page only after
   confirming that every row from that page and all preceding pages in the run
   was exported and imported. The exporter writes rows in API response order and
   the CSV has no page markers, so a failed file alone cannot confirm where a
   page ends.
3. If page completion is uncertain, retry from the last confirmed cursor. If you
   have no confirmed cursor, use the original `--before` value, or omit it if the
   original run omitted it. Keep the same dataset, product or currency, page size,
   and `--after` bound if supplied. Write to a fresh file and skip IDs already
   imported for that dataset and product or currency.

For example, a balance-history request with `--before 100` may return IDs 90 and
95 in that order. If the export fails while writing 95, you can import the
complete record for 90. Retry with `--before 100` and skip the already imported
90 so that 95 is imported once. Once both records are confirmed exported and
imported, you can continue with `--before 90`. Using that exclusive bound
before the page is complete would skip 95.

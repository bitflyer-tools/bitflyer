# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `bitflyer-console` opens an interactive Ruby session with a public HTTP client
  and an authenticated client when API credentials are set.
- `bitflyer-export` streams authenticated execution and balance history as CSV.
  `bitflyer-record-executions` captures live public executions as newline-delimited JSON.
- The public HTTP client exposes board state and current and historical Crypto CFD
  funding rates. The authenticated HTTP client exposes Crypto CFD margin change history.
- Both HTTP clients can iterate over execution history page by page. The authenticated
  client can also iterate over account balance history.
- The realtime client supports subscribing and unsubscribing on an open connection
  and maintaining live order books with best bid, best ask, and spread.
- `Bitflyer::MarketData.ohlcv` aggregates executions into open, high, low, close,
  and volume candles.

### Changed

- **Breaking:** Ruby 3.4 or later is required. Ruby 3.3 is no longer supported.

## [2.1.0] - 2026-11-07

### Added

- RBS type signatures in `sig/` and a `bundle exec rake steep` type check, so
  [Steep](https://github.com/soutaro/steep) and other RBS-based tools can check code that uses the gem.

## [2.0.3] - 2026-07-25

### Changed

- The public and authenticated HTTP clients now use Ruby's `Net::HTTP` instead of Faraday.
  The gem no longer depends on Faraday.

## [2.0.2] - 2026-02-03

### Changed

- Raised the minimum Faraday version to 2.0 and removed the `faraday_middleware` dependency.

## [2.0.1] - 2025-06-21

### Fixed

- Removed checked-in Bundler configuration and vendored development dependencies
  from the gem package.

## [2.0.0] - 2025-06-21

### Changed

- Set the minimum Ruby version to 3.1.
- Raised the minimum versions of Faraday to 1.0, `faraday_middleware` to 1.2,
  and `websocket-client-simple` to 0.9.

### Fixed

- Use the default realtime heartbeat interval and timeout when the server omits
  those values during setup.

## [1.4.0] - 2021-05-24

### Added

- The private HTTP client can fetch paginated balance history with
  `balance_history` and filter it by currency.

## [1.3.0] - 2021-05-11

### Added

- Realtime market data channels for `XRP_JPY`, `ETH_JPY`, `XLM_JPY`, and `MONA_JPY`.

## [1.2.0] - 2021-03-07

### Added

- Authenticated realtime subscriptions for child and parent order events.
- The `ready` and `disconnected` callbacks report realtime connection changes.

## [1.1.0] - 2021-02-16

### Added

- The public HTTP client accepts `count`, `before`, and `after` to paginate
  execution history.

## [1.0.1] - 2020-11-08

### Fixed

- The realtime client now waits for both the ping interval and the pong
  timeout to elapse before treating a connection as unresponsive.

## [1.0.0] - 2019-07-11

### Changed

- The public HTTP client switched from positional arguments to keywords.
  Use `product_code:` for `board`, `ticker`, and `executions`, and `from_date:`
  for `chats`.

## [0.3.0] - 2019-07-08

### Added

- Realtime channels for the `BTCJPY_MAT1WK`, `BTCJPY_MAT2WK`, and
  `BTCJPY_MAT3M` futures markets.

## [0.2.2] - 2019-01-06

### Fixed

- The realtime WebSocket client now loads the JSON library explicitly.

## [0.2.1] - 2019-01-06

### Changed

- The realtime client switched from PubNub to Socket.IO over WebSocket.

## [0.2.0] - 2018-01-31

### Added

- Realtime order book, ticker, and execution channels for `BCH_BTC`.

## [0.1.2] - 2017-08-05

### Fixed

- Restored public HTTP requests by initializing the connection without
  credentials and skipping request signing.

## [0.1.1] - 2017-07-29

### Fixed

- Removed a circular argument reference warning by defaulting `parameters`
  in `send_parent_order` to an empty hash.

## [0.1.0] - 2017-07-27

### Added

- The private HTTP client can place child and parent orders and request
  withdrawals to a bank account.

## [0.0.4] - 2017-07-27

### Added

- The private HTTP client can list and cancel child and parent orders,
  fetch account executions, and look up trading commissions.

## [0.0.3] - 2017-07-27

### Added

- Private HTTP methods for deposit addresses, registered bank accounts,
  and crypto and fiat deposit and withdrawal histories.

## [0.0.2] - 2017-07-26

### Added

- Authenticated HTTP requests for API key permissions, balances,
  collateral, and positions.

## [0.0.1] - 2017-07-26

### Added

- Initial public HTTP client for markets, exchange health, order books,
  tickers, executions, and chat messages.
- Realtime market data subscriptions through PubNub.

[Unreleased]: https://github.com/bitflyer-tools/bitflyer/compare/v2.1.0...master
[2.1.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.1.0
[2.0.3]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.3
[2.0.2]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.2
[2.0.1]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.1
[2.0.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.0
[1.4.0]: https://github.com/bitflyer-tools/bitflyer/tree/v1.4.0
[1.3.0]: https://github.com/bitflyer-tools/bitflyer/tree/v1.3.0
[1.2.0]: https://github.com/bitflyer-tools/bitflyer/tree/v1.2.0
[1.1.0]: https://github.com/bitflyer-tools/bitflyer/tree/v1.1.0
[1.0.1]: https://github.com/bitflyer-tools/bitflyer/tree/v1.0.1
[1.0.0]: https://github.com/bitflyer-tools/bitflyer/tree/v1.0.0
[0.3.0]: https://github.com/bitflyer-tools/bitflyer/tree/v0.3.0
[0.2.2]: https://github.com/bitflyer-tools/bitflyer/tree/v0.2.2
[0.2.1]: https://github.com/bitflyer-tools/bitflyer/tree/v0.2.1
[0.2.0]: https://github.com/bitflyer-tools/bitflyer/tree/v0.2.0
[0.1.2]: https://github.com/bitflyer-tools/bitflyer/tree/v0.1.2
[0.1.1]: https://github.com/bitflyer-tools/bitflyer/tree/v0.1.1
[0.1.0]: https://github.com/bitflyer-tools/bitflyer/tree/v0.1.0
[0.0.4]: https://github.com/bitflyer-tools/bitflyer/tree/v0.0.4
[0.0.3]: https://github.com/bitflyer-tools/bitflyer/tree/v0.0.3
[0.0.2]: https://github.com/bitflyer-tools/bitflyer/tree/v0.0.2
[0.0.1]: https://github.com/bitflyer-tools/bitflyer/tree/v0.0.1

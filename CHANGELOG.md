# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
See the [tags](https://github.com/bitflyer-tools/bitflyer/tags) for releases before 2.0.0.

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

[Unreleased]: https://github.com/bitflyer-tools/bitflyer/compare/v2.1.0...master
[2.1.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.1.0
[2.0.3]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.3
[2.0.2]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.2
[2.0.1]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.1
[2.0.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.0

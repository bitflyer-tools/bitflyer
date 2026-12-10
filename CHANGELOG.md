# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
See the [tags](https://github.com/bitflyer-tools/bitflyer/tags) for releases before 2.0.0.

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

[2.1.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.1.0
[2.0.3]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.3
[2.0.2]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.2
[2.0.1]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.1
[2.0.0]: https://github.com/bitflyer-tools/bitflyer/tree/v2.0.0

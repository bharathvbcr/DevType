# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

### Added

- Support for `--output-format json` in the CLI inspector.
- Deterministic snapshot ordering for multi-directory corpora.

### Changed

- Reduced idle memory footprint by pooling temporary UTF-8 buffers.

---

## [2.4.0] - 2026-09-15

### Added

- Added `verify` subcommand with exit codes:
  - `0` when all invariants pass
  - `1` when a regression gate fails
  - `2` when CLI arguments or configuration files are invalid
- Documented offline fallback behavior for `https://example.org/status`.

### Fixed

- Fixed fence termination when a closing backtick fence contains trailing spaces.
- Preserved `&amp;` and `&lt;` entities inside inline code documentation.
- Prevented ~~duplicate~~ stale cache entries from shadowing freshly built artifacts.

---

## [2.3.1] - 2026-08-02

### Security

- Rejected `javascript:` and `data:` link targets during HTML sanitization.
- Stripped inline event handler attributes from rendered SVG output.

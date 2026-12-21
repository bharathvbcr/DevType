# OrbitKV

Fast, embeddable key-value store with write-ahead logging and snapshot compaction.

> **Note:** This curated fixture models a typical open-source GitHub README for offline Markdown conformance and preview verification.

## Features

- Deterministic crash recovery via CRC32-framed WAL segments
- Zero-copy prefix scans with ~~legacy cursor locks~~ lock-free snapshots
- Built-in CLI and Swift/C FFI bindings

## Quick Start

```bash
orbitkv init --data-dir ./var/orbit
orbitkv put greeting "hello world"
orbitkv get greeting
```

```swift
import OrbitKV

let store = try OrbitStore(directory: URL(fileURLWithPath: "./var/orbit"))
try store.put("env", value: Data("production".utf8))
let value = try store.get("env")
```

## Storage Architecture

```mermaid
flowchart TD
    Client[Client Write] --> WAL[Append WAL Segment]
    WAL --> MemTable[In-Memory MemTable]
    MemTable --> Flush[Background Flush]
    Flush --> SSTable[Immutable SSTable]
    SSTable --> Compaction[Leveled Compaction]
```

## Benchmarks

| Operation | Median Latency | p99 Latency | Throughput |
| --- | ---: | ---: | ---: |
| Point `get` | 18 us | 64 us | 185,000 ops/s |
| Sequential `put` | 42 us | 140 us | 92,000 ops/s |
| Prefix scan (100 keys) | 110 us | 290 us | 31,000 ops/s |

## Roadmap

- [x] WAL checksum verification
- [x] Snapshot compaction
- [ ] Multi-region asynchronous replication

## Links

- Documentation: https://example.org/orbitkv/docs
- Issue tracker: [GitHub Issues](https://example.org/orbitkv/issues)

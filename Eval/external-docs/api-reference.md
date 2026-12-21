# Sync Engine API Reference

Curated technical API reference fixture exercising nested headings, parameter tables, inline code spans, and Mermaid sequence diagrams.

## Endpoints

### `POST /v1/sync/batches`

Submits a batch of encrypted mutation envelopes for durable persistence.

#### Request Parameters

| Field | Type | Required | Description |
| :--- | :--- | :---: | :--- |
| `deviceId` | `string` | Yes | Stable UUID for the originating client |
| `cursor` | `integer` | Yes | Last acknowledged server sequence number |
| `envelopes` | `array<object>` | Yes | Ordered list of `<= 100` mutation envelopes |
| `dryRun` | `boolean` | No | Validates schema without committing state |

#### Example Payload

```json
{
  "deviceId": "8f2a9c10-4b71-4e2f-9a10-2d4f6a8b0c12",
  "cursor": 1042,
  "envelopes": [
    { "id": "env_01", "op": "upsert", "ciphertext": "base64..." }
  ]
}
```

##### Error Codes

1. `400 Bad Request` — malformed JSON or unknown field.
2. `409 Conflict` — client `cursor` is behind the compacted horizon.
3. `429 Too Many Requests` — caller exceeded burst quota.

###### Idempotency Guarantee

Re-submitting an envelope with the same `id` is a no-op and returns the original `cursor`.

## Protocol Sequence

```mermaid
sequenceDiagram
    participant Client
    participant Gateway
    participant Ledger
    Client->>Gateway: POST /v1/sync/batches
    Gateway->>Ledger: Append envelopes atomically
    Ledger-->>Gateway: Committed cursor 1043
    Gateway-->>Client: 200 OK (cursor: 1043)
```

For migration guidance, see [Sync Migration Guide](https://example.org/docs/sync-migration).

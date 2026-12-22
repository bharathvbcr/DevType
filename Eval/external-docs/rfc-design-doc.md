# RFC 014: Bounded Offline Preview Lifecycle

- **Status:** Accepted
- **Authors:** Core Platform Team
- **Updated:** 2026-10-12

## Motivation

Embedded web previews must remain strictly offline, release memory promptly when closed, and surface deterministic diagnostics when cold starts exceed their latency budget.

> Any preview regression that drops diagram SVG output or weakens HTML sanitization must fail pull-request checks before merge.

## Lifecycle State Machine

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Loading: update(html)
    Loading --> Rendering: didFinishNavigation
    Rendering --> Ready: renderComplete
    Rendering --> Retry: timeout
    Retry --> Loading: tearDownAndRecreate
    Ready --> Idle: tearDown
```

## Design Constraints

1. **Zero network access**
   - Serve only bundled assets through a private custom scheme handler.
   - Enforce strict Content Security Policy headers (`default-src 'none'`).
2. **Bounded retries**
   - Retry transient cold-start timeouts at most once after tearing down the WebView instance.
   - Emit structured diagnostics (`readyState`, `renderState`, `mermaid`, `DOMPurify`) on final failure.
3. **Parity with native compilation**
   - Verify `plainText` equality between `compile` and `compilePreviewHTML`.
   - Ensure non-empty HTML output for every non-blank Markdown document.

## Compatibility

| Component | Minimum Version | Notes |
| --- | --- | --- |
| macOS Runner | 14.0 | Headless `WKWebView` offscreen window |
| CommonMark | 0.31.2 | Policy exclusions tracked separately |
| Mermaid | 11.x | `securityLevel: strict`, `htmlLabels: false` |

# DevType documentation

Use the guides below for the current application. Release notes describe particular versions; audits and design plans record their own scope and date.

```mermaid
flowchart TD
    subgraph Use["User & Features"]
        UG["User Guide<br/>(USER_GUIDE.md)"]
        Perm["Permissions & TCC<br/>(PERMISSIONS_GUIDE.md)"]
        Macro["Macro Reference<br/>(MACRO_REFERENCE.md)"]
        Voice["Voice Dictation<br/>(VOICE_DICTATION.md)"]
        Sec["Secrets Management<br/>(SECRETS.md)"]
    end

    subgraph Core["Architecture & Internals"]
        Arch["Technical Architecture<br/>(ARCHITECTURE.md)"]
        Targets["Subsystems & Targets:<br/>DevTypeApp · DevTypeAppCore · ExpanderEngine · DevTypeSafety · DevTypeCLI"]
        Arch --- Targets
    end

    subgraph Build["Build, Verification & Agent Governance"]
        Dev["Developer Guide<br/>(DEVELOPMENT.md)"]
        Agents["Agent Navigation (DevMap & GitPulse)<br/>(AGENTS.md)"]
        Council["DevCouncil Verification & Task Governance"]
    end

    Use --> Core
    Core --> Build
```

## Use DevType

| Guide | What it covers |
|---|---|
| [User guide](USER_GUIDE.md) | Installation, your first snippet, search, AI, voice, secrets, Recent Activity, everyday settings, and the checkout-only command line |
| [Permissions](PERMISSIONS_GUIDE.md) | Accessibility, Input Monitoring, microphone, Speech Recognition, and recovery |
| [Macro reference](MACRO_REFERENCE.md) | Mustache and TextExpander syntax, fill-ins, dates, counters, and nesting |
| [Voice dictation](VOICE_DICTATION.md) | Recognizer choices, readiness, correction, delivery modes, and saved recordings |
| [Secrets](../SECRETS.md) | Independent secret management, authentication, encrypted storage, and clipboard limits |
| [Support](../SUPPORT.md) | Expansion refusals, troubleshooting, and useful bug reports |
| [Privacy and security](../SECURITY.md) | Local processing, optional network paths, and private vulnerability reports |

## Build and maintain

| Guide | What it covers |
|---|---|
| [Development](DEVELOPMENT.md) | Repository commands, tests, `devtype-cli`, signing, installation, and release gates |
| [Benchmarks](BENCHMARKS.md) | Automated ABBA HID benchmark gate against macOS built-in Text Replacement (`NSUserReplacementItems`) |
| [Architecture](ARCHITECTURE.md) | SwiftPM targets, the command-line targets, injection lifecycle, providers, persistence, and diagnostics |
| [Contributing](../CONTRIBUTING.md) | Contribution workflow and engineering expectations |
| [Website](WEBSITE.md) | Static site ownership, local preview, verification, and hosting |

## Version history and engineering records

- [Release notes](releases/) — version-specific changes; the [published releases](https://github.com/bharathvbcr/DevType/releases) determine availability. [CHANGELOG.md](../CHANGELOG.md) mirrors the curated notes.
- [1.6.0 notes](releases/v1.6.0.md) — AI results that stay on your text, a Permissions tab and permission reset, secrets and dictation setup, an Accessibility tab, more export formats, and fuller Typinator and aText imports.
- [1.5.0 notes](releases/v1.5.0.md) — local and opt-in cloud AI, rich-text snippets, trigger aliases, context and shell macros, `.devtype` packages and three-way merge, new importers, dictation and spoken output, delivery rules, an in-app updater, and an accessibility pass.
- [1.2.0 notes](releases/v1.2.0.md) — structured refusals, honest recovery, voice remedies, a preview that answers, Recent Activity, Electron paste fallback, and on-device AI deferral handling.
- [1.1.0 notes](releases/v1.1.0.md) — independent Secrets, Backspace undo, delivery, and diagnostics changes.
- [Audits](audits/) — dated observations and remaining verification gates, not ongoing guarantees.
- [Voice redesign plan](VOICE_ENGINE_REDESIGN_PLAN.md) — design history; consult current architecture and source for what ships.
- [Unwired inventory](UNWIRED_INVENTORY.md) — a historical analysis; revalidate any candidate before removing code.

Screenshots illustrate the application and may predate recent UI changes. Current labels and readiness in the installed app take precedence.

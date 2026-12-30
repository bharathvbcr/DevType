#!/usr/bin/env python3
"""Synchronize marked documentation sections from docs/capabilities.json.

Usage:
  python3 Scripts/sync-docs-from-capabilities.py [--check] [--repo-root PATH]
"""

from __future__ import annotations

import argparse
import difflib
import html
import json
import re
import sys
from pathlib import Path

CAPABILITIES_REL = Path("docs/capabilities.json")

MARKER_PATTERN = re.compile(
    r"(?P<start><!-- CAPABILITIES:START:(?P<id>[A-Za-z0-9_-]+) -->)"
    r"(?P<body>.*?)"
    r"(?P<end><!-- CAPABILITIES:END:(?P=id) -->)",
    re.DOTALL,
)

README_IMPORTER_LABELS: dict[str, str] = {
    "typinator": "Typinator (`.tyset` / `.typinator`)",
    "devTypePackage": "DevType Package (`.devtype`)",
    "devTypeArchive": "DevType Archive (`.devtypelib`)",
}

README_EXPORTER_LABELS: dict[str, str] = {
    "devTypePackage": "DevType Package (`.devtype`)",
    "devTypePackageZip": "DevType Package Archive (`.devtype.zip`)",
    "devTypeArchive": "DevType Archive (`.devtypelib`)",
    "textExpander": "TextExpander (`.textexpander`)",
    "raycastJSON": "Raycast JSON",
    "alfred": "Alfred (`.alfredsnippets`)",
    "macOSTextReplacement": "macOS Text Replacements (`.plist`)",
}

HTML_IMPORTER_BODY_LABELS: dict[str, str] = {
    "textExpander": "TextExpander settings bundles and backups",
    "espanso": "Espanso YAML files, match folders, and packages",
    "typinator": "Typinator sets and archives",
    "devTypePackage": "DevType Package (.devtype)",
    "devTypeArchive": "DevType Archive",
    "devTypeJSON": "DevType JSON",
    "raycastJSON": "Raycast JSON",
    "csv": "CSV",
    "alfred": "Alfred collections",
    "macOSTextReplacement": "macOS Text Replacements (.plist or live list)",
}

HTML_EXPORTER_BODY_LABELS: dict[str, str] = {
    "devTypePackage": "DevType Package (.devtype)",
    "devTypePackageZip": "DevType Package Archive (.devtype.zip)",
    "devTypeArchive": "DevType Archive (.devtypelib)",
    "textExpander": "TextExpander (.textexpander)",
    "raycastJSON": "Raycast JSON",
    "alfred": "Alfred (.alfredsnippets)",
    "macOSTextReplacement": "macOS Text Replacements (.plist)",
}

USER_GUIDE_IMPORTER_DESCRIPTIONS: dict[str, str] = {
    "textExpander": (
        "a settings bundle (`.textexpandersettings`) or backup (`.textexpanderbackup`) "
        "— DevType auto-detects common sync locations."
    ),
    "espanso": "a config folder, `match` directory, package, or any `.yml` match file.",
    "typinator": (
        "a `Sets` folder (`~/Library/Application Support/Typinator/Sets/`), `.tyset` set, "
        "or `.typinator` archive — DevType auto-detects local Typinator libraries, adapts "
        "Typinator macros, and preserves set hierarchy and app rules."
    ),
    "devTypePackage": "a DevType library package (`.devtype` or `.devtype.zip`).",
    "devTypeArchive": "a DevType library archive (`.devtypelib`).",
    "devTypeJSON": "a native DevType library export (`.json`).",
    "raycastJSON": "exported Raycast snippet JSON files.",
    "csv": "comma-separated snippet tables with trigger and replacement columns.",
    "alfred": "Alfred snippet collections (`.alfredsnippets` or exported folders).",
    "macOSTextReplacement": (
        "a Text Replacements `.plist` dragged out of System Settings, or the live list on this Mac."
    ),
    "batch": (
        "select several files or folders at once; each is detected on its own and all of them "
        "land in one import review."
    ),
}

USER_GUIDE_EXPORTER_DESCRIPTIONS: dict[str, tuple[str, str]] = {
    "devTypePackage": (
        " (`.devtype`)",
        "Lossless macOS package bundle holding `snippets.json`, `Images/`, `muted-apps.json`, "
        "`app-rules.json`, portable `preferences.json`, and `injection-policies.json`.",
    ),
    "devTypePackageZip": (
        " (`.devtype.zip`)",
        "Portable ZIP archive of a `.devtype` package bundle.",
    ),
    "devTypeArchive": (
        " (`.devtypelib`)",
        "Lossless ZIP archive holding `library.json` and validated image attachments.",
    ),
    "json": (
        "",
        "Snippet groups and their metadata without bundled image files or device preferences.",
    ),
    "espansoYAML": (
        "",
        "Standard single-file YAML configuration compatible with Espanso.",
    ),
    "espansoDirectory": (
        "",
        "A `match/`-style directory containing one YAML file per group plus referenced images, written atomically.",
    ),
    "textExpander": (
        " (`.textexpander`)",
        "Standalone TextExpander XML property list with cursor (`%|`) and date-token translation.",
    ),
    "raycastJSON": (
        " (`.json`)",
        "Raycast snippet JSON array with translated dynamic placeholders (`{cursor}`, `{clipboard}`, `{date}`, `{argument}`).",
    ),
    "alfred": (
        " (`.alfredsnippets`)",
        "Alfred snippet archive with translated dynamic placeholders (`{cursor}`, `{clipboard}`, `{date}`, `{random}`, `{snippet}`).",
    ),
    "csv": (
        "",
        "Spreadsheet-friendly export with columns for title, trigger, replacement, and group.",
    ),
    "tsv": (
        "",
        "Tab-separated spreadsheet export with the same columns and formula-injection protection as CSV.",
    ),
    "macOSTextReplacement": (
        " (`.plist`)",
        "A Text Replacements property list (`Text Substitutions.plist`). It omits images, rich text "
        "formatting, and DevType-only settings such as AI transforms, case propagation, and group policies.",
    ),
}


def format_list(items: list[str], conjunction: str = "and") -> str:
    """Format a sequence of strings as an English Oxford-comma list."""
    if not items:
        return ""
    if len(items) == 1:
        return items[0]
    if len(items) == 2:
        return f"{items[0]} {conjunction} {items[1]}"
    return f"{', '.join(items[:-1])}, {conjunction} {items[-1]}"


def _concrete_importers(manifest: dict) -> list[dict]:
    return [f for f in manifest["importers"]["formats"] if f["id"] != "batch"]


def _has_batch_importer(manifest: dict) -> bool:
    return any(f["id"] == "batch" for f in manifest["importers"]["formats"])


def _hotkey_summary(manifest: dict) -> tuple[int, str]:
    items = manifest["globalHotkeys"]["items"]
    count = manifest["globalHotkeys"]["count"]
    bound = [h["title"] for h in items if h.get("defaultShortcut")]
    unbound = [h["title"] for h in items if not h.get("defaultShortcut")]
    if unbound:
        summary = f"{', '.join(bound)}, and, unbound by default, {format_list(unbound)}"
    else:
        summary = format_list(bound)
    return count, summary


def _render_html_jsonld(manifest: dict, existing_body: str) -> str:
    script_match = re.search(
        r'<script\s+type="application/ld\+json"\s*>(?P<payload>.*?)</script>',
        existing_body,
        re.DOTALL,
    )
    if not script_match:
        raise ValueError("docs/index.html html-jsonld region missing <script type=\"application/ld+json\">")
    data = json.loads(script_match.group("payload").strip())
    if not isinstance(data, dict):
        raise ValueError("docs/index.html JSON-LD payload must be a JSON object")

    concrete_importer_names = [f["name"] for f in _concrete_importers(manifest)]
    exporter_names = [f["name"] for f in manifest["exporters"]["formats"]]
    secret_vault = manifest["secretSync"]["fileName"]

    data["description"] = (
        "Native macOS menu bar app for snippets, Search-Only entries, and fill-in templates, "
        "voice dictation, Speak Selection, on-device writing tools, and independent secret management. "
        f"Imports {format_list(concrete_importer_names)} libraries."
    )
    data["featureList"] = [
        "Snippet, Search-Only, and template expansion with dates, fill-in fields, and cursor markers",
        "Command palette with structured library search and text tools",
        "Voice dictation with Apple Speech, Local AI, Local Whisper, or optional Gemini, plus Speak Selection",
        "On-device writing actions with Apple Foundation Models",
        f"Independent Secrets manager with encrypted storage and opt-in passphrase-encrypted {secret_vault} sync",
        "Muted Apps (denylist) or Allowlist mode with per-app trigger and delivery overrides",
        f"{format_list(concrete_importer_names)} import; {format_list(exporter_names)} export",
        "Recent Activity review and permission recovery",
    ]
    serialized = json.dumps(data, ensure_ascii=False, separators=(",", ":"))
    # Verify round-trip valid JSON-LD.
    json.loads(serialized)
    return f'\n  <script type="application/ld+json">\n  {serialized}\n  </script>\n  '


def _render_html_regions(manifest: dict) -> dict[str, str]:
    concrete_importers = _concrete_importers(manifest)
    concrete_importer_names = [f["name"] for f in concrete_importers]
    all_importers = manifest["importers"]["formats"]
    exporters = manifest["exporters"]["formats"]
    exporter_names = [f["name"] for f in exporters]
    secret_vault = manifest["secretSync"]["fileName"]
    rules_file = manifest["perAppRules"]["fileName"]
    hotkey_count, hotkey_list = _hotkey_summary(manifest)

    meta_desc = (
        "A native Mac menu bar app for reusable snippets, Search-Only entries, and templates, "
        "voice dictation with local or cloud engines, Speak Selection, on-device writing tools, "
        f"and independent secrets. Imports {format_list(concrete_importer_names)}. "
        "Free, open source, and built with Swift and AppKit."
    )

    import_body_items = [
        HTML_IMPORTER_BODY_LABELS.get(f["id"], f["name"]) for f in concrete_importers
    ]
    batch_clause = ", or multiple sources at once" if _has_batch_importer(manifest) else ""
    import_body = (
        f"<p>Import from Preferences → Snippets using {format_list(import_body_items, 'or')}"
        f"{batch_clause}. Review the import results for anything that needs attention.</p>"
    )

    import_lis = "".join(f"<li>{html.escape(f['name'])}</li>" for f in all_importers)
    import_list = f'<ul class="format-list" aria-label="Supported import sources">{import_lis}</ul>'

    export_body_items = [
        HTML_EXPORTER_BODY_LABELS.get(f["id"], f["name"]) for f in exporters
    ]
    export_body = (
        f"<p>Export to {format_list(export_body_items, 'or')}. Snippet exports exclude secret records; "
        f"full-library .devtype and .devtype.zip exports include the encrypted {html.escape(secret_vault)} "
        "by default, with a notice, and you can untick it to omit it.</p>"
    )

    export_lis = "".join(f"<li>{html.escape(f['name'])}</li>" for f in exporters)
    export_list = f'<ul class="format-list" aria-label="Supported export formats">{export_lis}</ul>'

    library_location_note = (
        "<p>Preferences → Snippets lets you move the library or link an existing one. "
        "If you choose a folder watched by iCloud Drive or another sync client, that provider handles those files. "
        "Local live secret keys remain in each Mac’s Keychain; for portable cross-Mac secret sync inside a "
        f".devtype package, turn on opt-in passphrase-encrypted <code>{html.escape(secret_vault)}</code> sync "
        f"(preserved when moving or converting a package layout).</p>"
    )

    faq_batch_clause = ", several at once if you like" if _has_batch_importer(manifest) else ""
    faq_library = (
        f"<p>Import {format_list(concrete_importer_names, 'or')} libraries from Preferences → Snippets"
        f"{faq_batch_clause}. Export snippets as {format_list(exporter_names, 'or')}. "
        "Secret values are stored separately and excluded from snippet exports; full-library .devtype and "
        f".devtype.zip exports include the encrypted {html.escape(secret_vault)} by default, with a notice, "
        "unless you untick it.</p>"
    )

    faq_shortcuts = (
        f"<p>Yes. Preferences → Hotkeys lets you rebind all {hotkey_count} global shortcuts: {hotkey_list}. "
        "Use Muted Apps (denylist) to pause expansion in specific apps, switch to Allowlist mode to expand only "
        f"in listed apps, and set per-app trigger and delivery overrides (stored in <code>{html.escape(rules_file)}</code>) "
        "in Preferences → General. Preferences → General also controls whether Backspace reverses a recent expansion.</p>"
    )

    return {
        "html-meta-description": f'\n  <meta name="description" content="{html.escape(meta_desc, quote=True)}">\n  ',
        "html-import-formats-body": import_body,
        "html-import-list": import_list,
        "html-export-formats-body": export_body,
        "html-export-list": export_list,
        "html-library-location-note": library_location_note,
        "html-faq-library": faq_library,
        "html-faq-shortcuts-filtering": faq_shortcuts,
    }


def _render_readme_regions(manifest: dict) -> dict[str, str]:
    concrete_importers = _concrete_importers(manifest)
    exporters = manifest["exporters"]["formats"]
    rules_file = manifest["perAppRules"]["fileName"]

    importer_parts = [README_IMPORTER_LABELS.get(f["id"], f["name"]) for f in concrete_importers]
    exporter_parts = [README_EXPORTER_LABELS.get(f["id"], f["name"]) for f in exporters]
    batch_phrase = ", or pick Multiple Sources at once" if _has_batch_importer(manifest) else ""

    import_export_bullet = (
        "\n- **Expand a few characters into the text you reuse.** Organize text, image, template, "
        "AI-action, and Search-Only (empty-trigger, Command Palette-only) snippets into groups. "
        f"Import {format_list(importer_parts, 'or')} snippets from **Preferences → Snippets**{batch_phrase}; "
        f"export to {format_list(exporter_parts, 'or')}.\n"
    )

    app_control_bullet = (
        "\n- **Control where expansion happens.** Mute apps in denylist mode or switch to **Allowlist** "
        f"mode to expand only in chosen apps, configure per-app trigger and delivery overrides (`{rules_file}`), "
        "keep snippets **Search-Only** in the Command Palette, pause during secure input, rebind global shortcuts, "
        "and choose whether Backspace reverses a recent expansion.\n"
    )

    return {
        "readme-import-export": import_export_bullet,
        "readme-app-control": app_control_bullet,
    }


def _render_user_guide_regions(manifest: dict) -> dict[str, str]:
    importers = manifest["importers"]["formats"]
    importer_count = manifest["importers"]["count"]
    exporters = manifest["exporters"]["formats"]
    exporter_count = manifest["exporters"]["count"]
    rules_file = manifest["perAppRules"]["fileName"]

    importer_lines = [
        f"2. Select your export file or folder from any of the {importer_count} supported formats:"
    ]
    for fmt in importers:
        desc = USER_GUIDE_IMPORTER_DESCRIPTIONS.get(fmt["id"], f"{fmt['name']} snippet library.")
        importer_lines.append(f"   - **{fmt['name']}**: {desc}")
    importers_block = "\n" + "\n".join(importer_lines) + "\n"

    exporter_lines = [
        f"Use **Export…** in **Preferences → Snippets** (or the Snippet Manager / Command Palette) "
        f"to save your library in any of the {exporter_count} supported formats:"
    ]
    for fmt in exporters:
        suffix, desc = USER_GUIDE_EXPORTER_DESCRIPTIONS.get(
            fmt["id"], ("", f"{fmt['name']} export format.")
        )
        exporter_lines.append(f"- **{fmt['name']}**{suffix}: {desc}")
    exporters_block = "\n" + "\n".join(exporter_lines) + "\n"

    app_filtering_block = (
        "\nApp filtering and per-app overrides are persisted in `"
        + rules_file
        + "` (and travel inside `.devtype` packages). In **Muted Apps** (denylist) mode, DevType expands "
        "everywhere except listed apps; in **Allowlist** mode, DevType expands only in listed apps. "
        "The menu bar adapts automatically (**Mute Frontmost App** / **Allow Frontmost App**, **Muted Apps…**), "
        "and per-app rules let you override trigger/delimiter policies and delivery backends for individual apps.\n"
    )

    return {
        "user-guide-importers": importers_block,
        "user-guide-exporters": exporters_block,
        "user-guide-app-filtering-summary": app_filtering_block,
    }


def sync_file_text(
    rel_path: str,
    text: str,
    regions: dict[str, str],
    *,
    manifest: dict | None = None,
    has_jsonld: bool = False,
) -> str:
    """Replace all marked capability regions in `text` deterministically."""
    expected_ids = set(regions.keys())
    if has_jsonld:
        expected_ids.add("html-jsonld")

    seen_ids: list[str] = []

    def _replace(match: re.Match[str]) -> str:
        region_id = match.group("id")
        seen_ids.append(region_id)
        if region_id == "html-jsonld" and has_jsonld:
            assert manifest is not None
            new_body = _render_html_jsonld(manifest, match.group("body"))
        elif region_id in regions:
            new_body = regions[region_id]
        else:
            raise ValueError(f"{rel_path}: unknown capability marker '{region_id}'")
        return f"{match.group('start')}{new_body}{match.group('end')}"

    updated = MARKER_PATTERN.sub(_replace, text)

    duplicates = sorted({rid for rid in seen_ids if seen_ids.count(rid) > 1})
    if duplicates:
        raise ValueError(f"{rel_path}: duplicate capability marker(s): {', '.join(duplicates)}")

    missing = sorted(expected_ids - set(seen_ids))
    if missing:
        raise ValueError(f"{rel_path}: missing capability marker(s): {', '.join(missing)}")

    return updated


def sync_repo(repo_root: Path, *, check: bool = False) -> tuple[int, list[str]]:
    """Sync or check all managed docs in `repo_root`. Returns (exit_code, messages)."""
    manifest_path = repo_root / CAPABILITIES_REL
    if not manifest_path.is_file():
        raise FileNotFoundError(f"missing capabilities manifest: {manifest_path}")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

    targets: list[tuple[str, dict[str, str], bool]] = [
        ("docs/index.html", _render_html_regions(manifest), True),
        ("README.md", _render_readme_regions(manifest), False),
        ("docs/USER_GUIDE.md", _render_user_guide_regions(manifest), False),
    ]

    messages: list[str] = []
    out_of_date = False

    for rel_path, regions, has_jsonld in targets:
        file_path = repo_root / rel_path
        if not file_path.is_file():
            raise FileNotFoundError(f"missing managed documentation file: {file_path}")
        original = file_path.read_text(encoding="utf-8")
        rendered = sync_file_text(rel_path, original, regions, manifest=manifest, has_jsonld=has_jsonld)
        if rendered != original:
            out_of_date = True
            if check:
                diff = "".join(
                    difflib.unified_diff(
                        original.splitlines(keepends=True),
                        rendered.splitlines(keepends=True),
                        fromfile=f"a/{rel_path}",
                        tofile=f"b/{rel_path}",
                    )
                )
                messages.append(
                    f"error: {rel_path} is out of sync with {CAPABILITIES_REL} "
                    f"(run: python3 Scripts/sync-docs-from-capabilities.py)\n{diff}"
                )
            else:
                file_path.write_text(rendered, encoding="utf-8", newline="\n")
                messages.append(f"updated {rel_path}")

    if check:
        if out_of_date:
            return 1, messages
        return 0, [f"ok: generated doc sections match {CAPABILITIES_REL}"]

    if not messages:
        return 0, [f"ok: all generated doc sections already up to date with {CAPABILITIES_REL}"]
    return 0, messages


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate shared documentation sections from docs/capabilities.json"
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Exit non-zero with a diff if any marked documentation section is out of date",
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory (defaults to parent of Scripts/)",
    )
    args = parser.parse_args(argv)

    try:
        code, messages = sync_repo(args.repo_root.resolve(), check=args.check)
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    stream = sys.stderr if code != 0 else sys.stdout
    for msg in messages:
        print(msg, file=stream)
    return code


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Generate a Sparkle 2 EdDSA-signed appcast.xml from curated Markdown release notes."""

import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import html
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
BUILD_RE = re.compile(r"^[0-9]+$")
MIN_OS_RE = re.compile(r"^[0-9]+(\.[0-9]+)*$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
LINK_RE = re.compile(r"\[([^\]]+)\]\((https://[^)\s]+)\)")
BOLD_RE = re.compile(r"\*\*([^*]+)\*\*")
CODE_RE = re.compile(r"`([^`]+)`")


def format_inline_markdown(text: str) -> str:
    """Convert a safe subset of inline Markdown to escaped HTML."""
    escaped = html.escape(text, quote=True)
    escaped = CODE_RE.sub(lambda m: f"<code>{m.group(1)}</code>", escaped)
    escaped = BOLD_RE.sub(lambda m: f"<strong>{m.group(1)}</strong>", escaped)
    escaped = LINK_RE.sub(
        lambda m: f'<a href="{m.group(2)}">{m.group(1)}</a>',
        escaped,
    )
    return escaped


def markdown_to_html(markdown_text: str) -> str:
    """Render curated release notes Markdown to clean HTML for Sparkle's release-notes pane."""
    parts: list[str] = []
    in_list = False
    paragraph_lines: list[str] = []

    def flush_paragraph() -> None:
        nonlocal paragraph_lines
        if paragraph_lines:
            joined = " ".join(paragraph_lines)
            parts.append(f"<p>{format_inline_markdown(joined)}</p>")
            paragraph_lines = []

    def close_list() -> None:
        nonlocal in_list
        if in_list:
            parts.append("</ul>")
            in_list = False

    for raw_line in markdown_text.splitlines():
        line = raw_line.strip()
        if not line:
            flush_paragraph()
            close_list()
            continue

        heading_match = re.match(r"^(#{1,4})\s+(.*)$", line)
        if heading_match:
            flush_paragraph()
            close_list()
            level = len(heading_match.group(1))
            parts.append(
                f"<h{level}>{format_inline_markdown(heading_match.group(2))}</h{level}>"
            )
            continue

        if line.startswith("- ") or line.startswith("* "):
            flush_paragraph()
            if not in_list:
                parts.append("<ul>")
                in_list = True
            parts.append(f"<li>{format_inline_markdown(line[2:].strip())}</li>")
            continue

        close_list()
        paragraph_lines.append(line)

    flush_paragraph()
    close_list()
    return "\n".join(parts)


def escape_cdata(content: str) -> str:
    """Prevent premature CDATA termination if the release notes contain ']]>'."""
    return content.replace("]]>", "]]]]><![CDATA[>")


def build_appcast_xml(
    *,
    version: str,
    build_version: str,
    min_system_version: str,
    dmg_length: int,
    ed_signature: str,
    download_url: str,
    feed_url: str,
    release_link: str,
    notes_markdown: str,
    pub_date: str,
) -> str:
    """Build and validate Sparkle 2 RSS 2.0 appcast XML."""
    if not SEMVER_RE.match(version):
        raise ValueError(f"version must be strict SemVer MAJOR.MINOR.PATCH (got {version!r})")
    if not BUILD_RE.match(build_version):
        raise ValueError(f"build_version must be numeric (got {build_version!r})")
    if not MIN_OS_RE.match(min_system_version):
        raise ValueError(
            f"min_system_version must be dotted numeric (got {min_system_version!r})"
        )
    if dmg_length <= 0:
        raise ValueError(f"dmg_length must be positive (got {dmg_length})")
    if not ed_signature.strip():
        raise ValueError("ed_signature must not be empty")
    for label, url in (
        ("download_url", download_url),
        ("feed_url", feed_url),
        ("release_link", release_link),
    ):
        if not url.startswith("https://"):
            raise ValueError(f"{label} must use https:// (got {url!r})")

    notes_html = markdown_to_html(notes_markdown)
    cdata_notes = escape_cdata(notes_html)

    xml_text = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
        "  <channel>\n"
        "    <title>DevType Updates</title>\n"
        f"    <link>{html.escape(feed_url, quote=True)}</link>\n"
        "    <description>Signed release feed for DevType for macOS.</description>\n"
        "    <language>en</language>\n"
        "    <item>\n"
        f"      <title>DevType {html.escape(version, quote=True)}</title>\n"
        f"      <link>{html.escape(release_link, quote=True)}</link>\n"
        f"      <pubDate>{html.escape(pub_date, quote=True)}</pubDate>\n"
        f"      <sparkle:version>{html.escape(build_version, quote=True)}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{html.escape(version, quote=True)}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>{html.escape(min_system_version, quote=True)}</sparkle:minimumSystemVersion>\n"
        f"      <description><![CDATA[{cdata_notes}]]></description>\n"
        "      <enclosure\n"
        f'        url="{html.escape(download_url, quote=True)}"\n'
        f'        sparkle:edSignature="{html.escape(ed_signature.strip(), quote=True)}"\n'
        f'        length="{dmg_length}"\n'
        '        type="application/octet-stream" />\n'
        "    </item>\n"
        "  </channel>\n"
        "</rss>\n"
    )

    # Validate well-formed XML before returning.
    ET.fromstring(xml_text)
    return xml_text


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate Sparkle 2 appcast.xml for a signed DevType release."
    )
    parser.add_argument("--version", required=True, help="Strict SemVer MAJOR.MINOR.PATCH")
    parser.add_argument("--build-version", required=True, help="Numeric CFBundleVersion")
    parser.add_argument(
        "--min-system-version",
        default="14.0",
        help="Minimum macOS version (default: 14.0)",
    )
    parser.add_argument("--dmg", required=True, type=Path, help="Path to signed release DMG")
    parser.add_argument("--signature", required=True, help="Base64 EdDSA signature from sign_update")
    parser.add_argument("--notes", required=True, type=Path, help="Path to docs/releases/v<ver>.md")
    parser.add_argument(
        "--repo",
        default="bharathvbcr/DevType",
        help="GitHub owner/repo (default: bharathvbcr/DevType)",
    )
    parser.add_argument(
        "--feed-url",
        default=None,
        help="Override HTTPS feed URL (defaults to GitHub Releases latest/download/appcast.xml)",
    )
    parser.add_argument(
        "--download-url",
        default=None,
        help="Override HTTPS enclosure URL (defaults to GitHub Releases tag download URL)",
    )
    parser.add_argument(
        "--pub-date",
        default=None,
        help="Override RFC 2822 publication timestamp (defaults to current UTC time)",
    )
    parser.add_argument("--output", required=True, type=Path, help="Output appcast.xml path")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    if not REPO_RE.match(args.repo):
        print(f"error: invalid GitHub repository {args.repo!r}", file=sys.stderr)
        return 1
    if not args.dmg.is_file():
        print(f"error: DMG not found: {args.dmg}", file=sys.stderr)
        return 1
    dmg_length = args.dmg.stat().st_size
    if dmg_length <= 0:
        print(f"error: DMG is empty: {args.dmg}", file=sys.stderr)
        return 1
    if not args.notes.is_file():
        print(f"error: release notes not found: {args.notes}", file=sys.stderr)
        return 1
    notes_markdown = args.notes.read_text(encoding="utf-8")
    if not notes_markdown.strip():
        print(f"error: release notes are empty: {args.notes}", file=sys.stderr)
        return 1

    tag = f"v{args.version}"
    feed_url = (
        args.feed_url
        or f"https://github.com/{args.repo}/releases/latest/download/appcast.xml"
    )
    download_url = (
        args.download_url
        or f"https://github.com/{args.repo}/releases/download/{tag}/{args.dmg.name}"
    )
    release_link = f"https://github.com/{args.repo}/releases/tag/{tag}"
    pub_date = args.pub_date or format_datetime(datetime.now(timezone.utc), usegmt=True)

    try:
        xml_text = build_appcast_xml(
            version=args.version,
            build_version=args.build_version,
            min_system_version=args.min_system_version,
            dmg_length=dmg_length,
            ed_signature=args.signature,
            download_url=download_url,
            feed_url=feed_url,
            release_link=release_link,
            notes_markdown=notes_markdown,
            pub_date=pub_date,
        )
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(xml_text, encoding="utf-8")
    print(f"generated Sparkle appcast: {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

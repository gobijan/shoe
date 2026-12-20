#!/usr/bin/env python3
"""
Static documentation generator for the Shoe website (macos/site/docs/).

Reads Markdown files from macos/site/docs-src/ and release notes from
macos/site/releases.json (or live from GitHub Releases with --fetch-releases),
and generates:
  - macos/site/docs/index.html and macos/site/docs/<slug>/index.html
  - macos/site/docs/index.md and macos/site/docs/<slug>.md (raw Markdown alternates)
  - macos/site/docs/docs.css and macos/site/docs/docs.js
  - macos/site/docs/search.json (client-side search index)
  - macos/site/docs/llms.txt and llms-full.txt (LLM-friendly documentation indexes)
  - macos/site/changelog.xml (Atom 1.0 feed for releases)

Zero external dependencies (Python 3 standard library only).
"""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import html
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path

SITE_DIR = Path(__file__).resolve().parent
REPO_ROOT = SITE_DIR.parent.parent
SRC_DIR = SITE_DIR / "docs-src"
OUT_DIR = SITE_DIR / "docs"
MESON_FILE = SITE_DIR.parent / "meson.build"
INDEX_HTML = SITE_DIR / "index.html"
RELEASES_JSON = SITE_DIR / "releases.json"
CHANGELOG_XML = SITE_DIR / "changelog.xml"

SITE_CANONICAL = "https://screenisland.com/shoe"
CANONICAL_BASE = f"{SITE_CANONICAL}/docs"
RELEASES_API = "https://api.github.com/repos/gobijan/shoe/releases?per_page=100"

SECTION_ORDER = [
    "Start",
    "Features",
    "Customize",
    "Automate",
]

CALLOUT_LABELS = {
    "NOTE": "Note",
    "TIP": "Tip",
    "IMPORTANT": "Important",
    "WARNING": "Warning",
}


_ASSET_HASH_CACHE: dict[Path, str] = {}


def asset_hash(path: Path) -> str:
    resolved = path.resolve()
    if resolved not in _ASSET_HASH_CACHE:
        if not resolved.is_file():
            return ""
        _ASSET_HASH_CACHE[resolved] = hashlib.sha256(resolved.read_bytes()).hexdigest()[:8]
    return _ASSET_HASH_CACHE[resolved]


def bust_url(url: str, base_dir: Path) -> str:
    """Append ?v=<8-char sha256> to a relative local asset URL when the file exists."""
    clean = url.split("?", 1)[0]
    h = asset_hash(base_dir / clean)
    return f"{clean}?v={h}" if h else url


def bust_index_html() -> None:
    """Stamp content hashes onto asset references in macos/site/index.html (used by CI deploy)."""
    text = INDEX_HTML.read_text("utf-8")
    assets = (
        "base.css",
        "theme.js",
        "themes.js",
        "quake.js",
        "demo.mp4",
        "demo.webp",
        "splits.webp",
        "splits-small.webp",
        "switcher.webp",
        "switcher-small.webp",
        "favicon.svg",
    )
    for name in assets:
        h = asset_hash(SITE_DIR / name)
        if not h:
            continue
        pat = re.compile(rf'(?<![A-Za-z0-9_./-]){re.escape(name)}(?:\?v=[0-9a-f]+)?(?=["\')\s])')
        text = pat.sub(f"{name}?v={h}", text)
    og_h = asset_hash(SITE_DIR / "og.jpg")
    if og_h:
        text = re.sub(
            rf"{re.escape(SITE_CANONICAL)}/og\.jpg(?:\?v=[0-9a-f]+)?",
            f"{SITE_CANONICAL}/og.jpg?v={og_h}",
            text,
        )
    INDEX_HTML.write_text(text, "utf-8")


@dataclass
class Heading:
    level: int
    text: str
    slug: str


@dataclass
class Page:
    src_path: Path | None
    slug: str  # "" for index.md, otherwise e.g. "sessions"
    title: str
    description: str
    section: str
    order: int
    raw_markdown: str
    body_markdown: str
    html_body: str = ""
    headings: list[Heading] = field(default_factory=list)
    plain_text: str = ""
    edit_url: str = ""
    edit_label: str = "Edit"

    @property
    def is_index(self) -> bool:
        return self.slug == ""

    @property
    def out_html(self) -> Path:
        return OUT_DIR / "index.html" if self.is_index else OUT_DIR / self.slug / "index.html"

    @property
    def out_md(self) -> Path:
        return OUT_DIR / "index.md" if self.is_index else OUT_DIR / f"{self.slug}.md"

    @property
    def canonical_url(self) -> str:
        return f"{CANONICAL_BASE}/" if self.is_index else f"{CANONICAL_BASE}/{self.slug}/"

    @property
    def md_href(self) -> str:
        return "index.md" if self.is_index else f"../{self.slug}.md"

    def href_from(self, current: Page) -> str:
        prefix = "" if current.is_index else "../"
        return f"{prefix}" if self.is_index else f"{prefix}{self.slug}/"

    @property
    def site_root(self) -> str:
        return "../" if self.is_index else "../../"

    @property
    def docs_root(self) -> str:
        return "" if self.is_index else "../"


def read_shoe_version() -> str:
    if MESON_FILE.exists():
        m = re.search(r"^shoe_version\s*=\s*'([^']+)'", MESON_FILE.read_text("utf-8"), re.M)
        if m:
            return m.group(1)
    return "1.2.2"


def read_last_update() -> str:
    if INDEX_HTML.exists():
        m = re.search(r'id="nav-meta">Last update:\s*([^<]+)<', INDEX_HTML.read_text("utf-8"))
        if m:
            return m.group(1).strip()
    return ""


def parse_semver_tag(tag: str) -> tuple[int, int, int] | None:
    m = re.match(r"^v(\d+)\.(\d+)\.(\d+)(?:-[0-9A-Za-z.]+)?$", tag.strip())
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def normalize_releases(raw: list[dict]) -> list[dict]:
    items: list[dict] = []
    seen: set[str] = set()
    for rel in raw:
        if not isinstance(rel, dict):
            continue
        if rel.get("draft") or rel.get("prerelease"):
            continue
        tag = str(rel.get("tag_name") or "").strip()
        if not tag or tag in seen or parse_semver_tag(tag) is None:
            continue
        seen.add(tag)
        items.append(
            {
                "tag_name": tag,
                "name": str(rel.get("name") or f"Shoe {tag.lstrip('v')}").strip(),
                "published_at": str(rel.get("published_at") or "").strip(),
                "html_url": str(
                    rel.get("html_url") or f"https://github.com/gobijan/shoe/releases/tag/{tag}"
                ).strip(),
                "body": str(rel.get("body") or "").replace("\r\n", "\n").strip(),
            }
        )
    items.sort(
        key=lambda r: (parse_semver_tag(r["tag_name"]) or (0, 0, 0), r["published_at"]),
        reverse=True,
    )
    return items


def fetch_releases_from_github() -> list[dict]:
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "shoe-docs-builder",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"

    url: str | None = RELEASES_API
    collected: list[dict] = []
    while url:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=20) as resp:
            chunk = json.loads(resp.read().decode("utf-8"))
            if isinstance(chunk, list):
                collected.extend(chunk)
            link_hdr = resp.headers.get("Link") or ""
            m = re.search(r'<([^>]+)>;\s*rel="next"', link_hdr)
            url = m.group(1) if m else None
    return normalize_releases(collected)


def load_releases(fetch: bool = False, update_cache: bool = False) -> list[dict]:
    if fetch or update_cache:
        try:
            releases = fetch_releases_from_github()
            if releases:
                if update_cache:
                    RELEASES_JSON.write_text(
                        json.dumps(releases, indent=2, ensure_ascii=False) + "\n", "utf-8"
                    )
                return releases
        except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
            if update_cache:
                sys.exit(f"error: failed to fetch GitHub releases: {exc}")
            print(f"warning: could not fetch GitHub releases ({exc}); using releases.json fallback", file=sys.stderr)

    if RELEASES_JSON.exists():
        return normalize_releases(json.loads(RELEASES_JSON.read_text("utf-8")))
    return []


def format_release_date(iso_str: str) -> tuple[str, str]:
    """Return (human display date e.g. 'Dec 15, 2026', YYYY-MM-DD)."""
    if not iso_str:
        return ("", "")
    try:
        dt = datetime.fromisoformat(iso_str.replace("Z", "+00:00")).astimezone(timezone.utc)
        return (f"{dt.strftime('%b')} {dt.day}, {dt.year}", dt.strftime("%Y-%m-%d"))
    except ValueError:
        return (iso_str[:10], iso_str[:10])


def build_changelog_page(releases: list[dict]) -> tuple[Page, list[tuple[dict, str]]]:
    """Build the Changelog Page (with custom editorial HTML + clean Markdown) and rendered HTML bodies."""
    md_sections: list[str] = [
        "Updates arrive automatically via **Shoe › Check for Updates…** or `brew upgrade --cask shoe`. "
        f"Subscribe via the [Atom feed]({SITE_CANONICAL}/changelog.xml) or browse all builds on "
        "[GitHub Releases](https://github.com/gobijan/shoe/releases).",
        "",
    ]

    page = Page(
        src_path=None,
        slug="changelog",
        title="Changelog",
        description="Release history for Shoe, pulled directly from GitHub Releases.",
        section="Start",
        order=3,
        raw_markdown="",
        body_markdown="",
        edit_url="https://github.com/gobijan/shoe/releases",
        edit_label="GitHub Releases",
    )

    html_parts: list[str] = [
        '<div class="changelog-bar">'
        '<span>Updates via <strong>Shoe › Check for Updates…</strong> or <code>brew upgrade --cask shoe</code></span>'
        '<span class="changelog-bar-links">'
        '<a href="../../changelog.xml">Atom feed</a>'
        '<span aria-hidden="true">·</span>'
        '<a href="https://github.com/gobijan/shoe/releases" target="_blank" rel="noopener">GitHub</a>'
        "</span>"
        "</div>"
    ]
    headings: list[Heading] = []
    seen_slugs: dict[str, int] = {}
    rendered_entries: list[tuple[dict, str]] = []

    if not releases:
        html_parts.append(
            '<p>See all releases on <a href="https://github.com/gobijan/shoe/releases" '
            'target="_blank" rel="noopener">GitHub Releases</a>.</p>'
        )

    for idx, rel in enumerate(releases):
        tag = rel["tag_name"]
        slug = slugify(tag, seen_slugs)
        display_date, short_date = format_release_date(rel["published_at"])
        body_md = rel["body"] or f"Release {tag}."
        body_html, _ = render_markdown(body_md, page)
        rendered_entries.append((rel, body_html))

        headings.append(Heading(level=2, text=tag, slug=slug))
        badge_html = '<span class="release-badge">Latest</span>' if idx == 0 else ""
        date_html = (
            f'<time datetime="{html.escape(rel["published_at"], quote=True)}">{html.escape(display_date)}</time>'
            f'<span aria-hidden="true">·</span>'
            if display_date
            else ""
        )
        html_parts.append(
            f'<section class="release" aria-labelledby="{slug}">'
            f'<div class="release-head">'
            f'<div class="release-title">'
            f'<h2 id="{slug}">{html.escape(tag)}'
            f'<a class="anchor" href="#{slug}" aria-label="Link to {html.escape(tag, quote=True)}">#</a></h2>'
            f"{badge_html}"
            f"</div>"
            f'<div class="release-meta">'
            f"{date_html}"
            f'<a href="{html.escape(rel["html_url"], quote=True)}" target="_blank" rel="noopener">GitHub</a>'
            f"</div>"
            f"</div>"
            f'<div class="release-body">{body_html}</div>'
            f"</section>"
        )

        date_suffix = f" ({short_date})" if short_date else ""
        md_sections.append(f"## {tag}{date_suffix}")
        md_sections.append("")
        md_sections.append(body_md)
        md_sections.append("")
        md_sections.append(f"[View {tag} on GitHub]({rel['html_url']})")
        md_sections.append("")

    page.body_markdown = "\n".join(md_sections).strip() + "\n"
    page.raw_markdown = page.body_markdown
    page.html_body = "\n".join(html_parts)
    page.headings = headings
    page.plain_text = strip_for_search(page.body_markdown)
    return page, rendered_entries


def render_atom_feed(rendered_entries: list[tuple[dict, str]]) -> str:
    updated = (
        rendered_entries[0][0]["published_at"]
        if rendered_entries and rendered_entries[0][0]["published_at"]
        else datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    )
    entry_xml: list[str] = []
    seen_slugs: dict[str, int] = {}
    for rel, body_html in rendered_entries:
        tag = rel["tag_name"]
        slug = slugify(tag, seen_slugs)
        pub = rel["published_at"] or updated
        page_url = f"{CANONICAL_BASE}/changelog/#{slug}"
        entry_xml.append(
            "  <entry>\n"
            f"    <title>{html.escape(rel['name'])}</title>\n"
            f'    <link rel="alternate" type="text/html" href="{html.escape(page_url, quote=True)}"/>\n'
            f'    <link rel="related" type="text/html" href="{html.escape(rel["html_url"], quote=True)}"/>\n'
            f"    <id>{html.escape(rel['html_url'])}</id>\n"
            f"    <updated>{html.escape(pub)}</updated>\n"
            f'    <content type="html">{html.escape(body_html)}</content>\n'
            "  </entry>"
        )
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<feed xmlns="http://www.w3.org/2005/Atom">\n'
        "  <title>Shoe Changelog</title>\n"
        "  <subtitle>Release notes for Shoe, the persistent terminal for Mac.</subtitle>\n"
        f'  <link rel="self" type="application/atom+xml" href="{SITE_CANONICAL}/changelog.xml"/>\n'
        f'  <link rel="alternate" type="text/html" href="{CANONICAL_BASE}/changelog/"/>\n'
        f"  <id>{SITE_CANONICAL}/changelog.xml</id>\n"
        f"  <updated>{html.escape(updated)}</updated>\n"
        "  <author><name>Bijan Rahnema</name></author>\n"
        + "\n".join(entry_xml)
        + ("\n" if entry_xml else "")
        + "</feed>\n"
    )


def slugify(text: str, seen: dict[str, int]) -> str:
    plain = re.sub(r"<[^>]+>", "", text)
    plain = re.sub(r"`([^`]+)`", r"\1", plain)
    plain = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", plain)
    plain = plain.lower()
    plain = re.sub(r"[^a-z0-9]+", "-", plain).strip("-")
    base = plain or "section"
    count = seen.get(base, 0)
    seen[base] = count + 1
    return base if count == 0 else f"{base}-{count}"


def parse_frontmatter(text: str, path: Path) -> tuple[dict[str, str], str]:
    if not text.startswith("---\n"):
        raise ValueError(f"{path}: missing YAML frontmatter")
    end = text.find("\n---\n", 4)
    if end == -1:
        raise ValueError(f"{path}: unterminated YAML frontmatter")
    meta_block = text[4:end]
    body = text[end + 5 :].lstrip("\n")
    meta: dict[str, str] = {}
    for line in meta_block.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or ":" not in line:
            continue
        k, v = line.split(":", 1)
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        meta[k.strip()] = v
    return meta, body


def rewrite_doc_link(url: str, page: Page) -> str:
    if url.startswith(("http://", "https://", "mailto:", "#", "/")):
        return url
    anchor = ""
    target = url
    if "#" in url:
        target, anchor = url.split("#", 1)
        anchor = "#" + anchor
    if target.endswith(".md"):
        stem = target[:-3]
        if stem == "index":
            return f"{page.docs_root}{anchor}" if anchor else (page.docs_root or "./")
        return f"{page.docs_root}{stem}/{anchor}"
    return url


def render_inline_simple(text: str, placeholders: list[str]) -> str:
    text = html.escape(text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)", r"<em>\1</em>", text)
    for idx, frag in enumerate(placeholders):
        text = text.replace(f"\x00PH{idx}\x00", frag)
    return text


def render_inline(text: str, page: Page) -> str:
    placeholders: list[str] = []

    def stash(fragment: str) -> str:
        idx = len(placeholders)
        placeholders.append(fragment)
        return f"\x00PH{idx}\x00"

    # 1. Preserve explicit <kbd>...</kbd> tags before code spans
    def repl_kbd(m: re.Match[str]) -> str:
        return stash(f"<kbd>{html.escape(m.group(1))}</kbd>")

    text = re.sub(r"<kbd>(.*?)</kbd>", repl_kbd, text)

    # 2. Backtick code spans
    def repl_code(m: re.Match[str]) -> str:
        code = m.group(2)
        if code.startswith(" ") and code.endswith(" ") and code.strip():
            code = code[1:-1]
        return stash(f"<code>{html.escape(code)}</code>")

    text = re.sub(r"(`+)(.+?)\1", repl_code, text)

    # 3. Markdown links [label](url)
    def repl_link(m: re.Match[str]) -> str:
        label_raw = m.group(1)
        url_raw = m.group(2).strip()
        resolved = rewrite_doc_link(url_raw, page)
        external = resolved.startswith(("http://", "https://"))
        attrs = ' target="_blank" rel="noopener"' if external else ""
        label_html = render_inline_simple(label_raw, placeholders)
        return stash(f'<a href="{html.escape(resolved, quote=True)}"{attrs}>{label_html}</a>')

    text = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", repl_link, text)

    # 4. Escape remaining raw HTML
    text = html.escape(text)

    # 5. Bold, italic, strikethrough
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    text = re.sub(r"(?<!\*)\*(?!\s)(.+?)(?<!\s)\*(?!\*)", r"<em>\1</em>", text)
    text = re.sub(r"~~(.+?)~~", r"<del>\1</del>", text)

    # 6. Restore stashed HTML fragments
    for idx, frag in enumerate(placeholders):
        text = text.replace(f"\x00PH{idx}\x00", frag)

    return text


def split_table_row(line: str) -> list[str]:
    stripped = line.strip()
    if stripped.startswith("|"):
        stripped = stripped[1:]
    if stripped.endswith("|"):
        stripped = stripped[:-1]
    cells: list[str] = []
    cur: list[str] = []
    in_code = False
    in_kbd = False
    i = 0
    while i < len(stripped):
        if not in_code and stripped.startswith("<kbd>", i):
            in_kbd = True
            cur.append("<kbd>")
            i += 5
            continue
        if in_kbd and stripped.startswith("</kbd>", i):
            in_kbd = False
            cur.append("</kbd>")
            i += 6
            continue
        ch = stripped[i]
        if ch == "\\" and i + 1 < len(stripped) and stripped[i + 1] == "|":
            cur.append("|")
            i += 2
            continue
        if ch == "`" and not in_kbd:
            in_code = not in_code
            cur.append(ch)
        elif ch == "|" and not in_code and not in_kbd:
            cells.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
        i += 1
    cells.append("".join(cur).strip())
    return cells


def is_table_separator(line: str) -> bool:
    cells = split_table_row(line)
    if not cells:
        return False
    return all(re.fullmatch(r":?-{3,}:?", c.strip()) is not None for c in cells)


def parse_table_alignments(line: str) -> list[str]:
    aligns: list[str] = []
    for c in split_table_row(line):
        c = c.strip()
        if c.startswith(":") and c.endswith(":"):
            aligns.append("center")
        elif c.endswith(":"):
            aligns.append("right")
        else:
            aligns.append("left")
    return aligns


def render_markdown(md: str, page: Page) -> tuple[str, list[Heading]]:
    lines = md.splitlines()
    n = len(lines)
    i = 0
    out: list[str] = []
    headings: list[Heading] = []
    seen_slugs: dict[str, int] = {}

    def starts_block(idx: int) -> bool:
        if idx >= n:
            return True
        s = lines[idx]
        st = s.strip()
        if not st or st.startswith("```"):
            return True
        if re.match(r"^#{1,4}\s+", s) or re.match(r"^([-*_])\1{2,}\s*$", st):
            return True
        if s.lstrip().startswith(">"):
            return True
        if re.match(r"^\s*[-*+]\s+", s) or re.match(r"^\s*\d+\.\s+", s):
            return True
        if "|" in s and idx + 1 < n and is_table_separator(lines[idx + 1]):
            return True
        if re.match(r"^!\[[^\]]*\]\([^)]+\)\s*$", st):
            return True
        return False

    while i < n:
        line = lines[i]
        stripped = line.strip()

        if not stripped:
            i += 1
            continue

        # Fenced code block (minimal, hover copy button, no bulky header bar)
        fence = re.match(r"^```([a-zA-Z0-9_-]*)\s*$", stripped)
        if fence:
            lang = fence.group(1).lower()
            code_lines: list[str] = []
            i += 1
            while i < n and not lines[i].strip().startswith("```"):
                code_lines.append(lines[i])
                i += 1
            if i < n:
                i += 1
            code_raw = "\n".join(code_lines)
            out.append(
                '<div class="code-block">'
                '<button class="code-copy" type="button" aria-label="Copy code">Copy</button>'
                f'<pre><code class="lang-{html.escape(lang or "text")}">{html.escape(code_raw)}</code></pre>'
                "</div>"
            )
            continue

        # Standalone figure image: ![alt](src)
        im = re.match(r"^!\[([^\]]*)\]\(([^)]+)\)\s*$", stripped)
        if im:
            alt = im.group(1).strip()
            src = im.group(2).strip()
            base_dir = page.out_html.parent
            busted_src = bust_url(src, base_dir)
            srcset_attr = ""
            if src.endswith(".webp"):
                small_rel = src[:-5] + "-small.webp"
                small_name = Path(small_rel).name
                if (SITE_DIR / small_name).is_file():
                    busted_small = bust_url(small_rel, base_dir)
                    srcset_attr = f' srcset="{html.escape(busted_small)} 1x, {html.escape(busted_src)} 2x"'
            caption_html = f"<figcaption>{html.escape(alt)}</figcaption>" if alt else ""
            out.append(
                f'<figure class="doc-figure">'
                f'<img src="{html.escape(busted_src)}"{srcset_attr} alt="{html.escape(alt)}" loading="lazy" decoding="async">'
                f"{caption_html}"
                f"</figure>"
            )
            i += 1
            continue

        # Horizontal rule
        if re.match(r"^([-*_])\1{2,}\s*$", stripped):
            out.append("<hr>")
            i += 1
            continue

        # Headings (# .. ####)
        hm = re.match(r"^(#{1,4})\s+(.*?)\s*#*\s*$", line)
        if hm:
            level = len(hm.group(1))
            raw_text = hm.group(2)
            plain_title = re.sub(r"<[^>]+>", "", re.sub(r"`([^`]+)`", r"\1", raw_text))
            plain_title = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", plain_title)
            if level == 1:
                i += 1
                continue
            slug = slugify(raw_text, seen_slugs)
            if level == 2:
                headings.append(Heading(level=level, text=plain_title, slug=slug))
            inner = render_inline(raw_text, page)
            out.append(
                f'<h{level} id="{slug}">'
                f'{inner}<a class="anchor" href="#{slug}" aria-label="Link to {html.escape(plain_title, quote=True)}">#</a>'
                f"</h{level}>"
            )
            i += 1
            continue

        # Blockquote / minimal editorial callout
        if line.lstrip().startswith(">"):
            q_lines: list[str] = []
            while i < n and lines[i].lstrip().startswith(">"):
                q_lines.append(re.sub(r"^\s*>\s?", "", lines[i]))
                i += 1
            callout_match = re.match(r"^\[!(NOTE|TIP|IMPORTANT|WARNING)\]\s*(.*)$", q_lines[0].strip())
            if callout_match:
                kind = callout_match.group(1)
                first_rest = callout_match.group(2).strip()
                label = CALLOUT_LABELS[kind]
                body_lines = ([first_rest] if first_rest else []) + q_lines[1:]
                inner_html, _ = render_markdown("\n".join(body_lines), page)
                out.append(
                    '<aside class="callout" role="note">'
                    f'<p class="callout-label">{label}</p>'
                    f'<div class="callout-body">{inner_html}</div>'
                    "</aside>"
                )
            else:
                inner_html, _ = render_markdown("\n".join(q_lines), page)
                out.append(f"<blockquote>{inner_html}</blockquote>")
            continue

        # GFM Table
        if "|" in line and i + 1 < n and is_table_separator(lines[i + 1]):
            headers = split_table_row(line)
            aligns = parse_table_alignments(lines[i + 1])
            i += 2
            rows: list[list[str]] = []
            while i < n and lines[i].strip() and "|" in lines[i]:
                rows.append(split_table_row(lines[i]))
                i += 1

            def align_attr(col_idx: int) -> str:
                if col_idx < len(aligns) and aligns[col_idx] != "left":
                    return f' style="text-align:{aligns[col_idx]}"'
                return ""

            thead = "".join(
                f'<th scope="col"{align_attr(ci)}>{render_inline(h, page)}</th>'
                for ci, h in enumerate(headers)
            )
            tbody_rows: list[str] = []
            for r in rows:
                tds = "".join(
                    f"<td{align_attr(ci)}>{render_inline(cell, page)}</td>"
                    for ci, cell in enumerate(r)
                )
                tbody_rows.append(f"<tr>{tds}</tr>")
            out.append(
                '<div class="table-wrap">'
                f"<table><thead><tr>{thead}</tr></thead>"
                f"<tbody>{''.join(tbody_rows)}</tbody></table>"
                "</div>"
            )
            continue

        # Unordered or ordered list
        ul_m = re.match(r"^(\s*)[-*+]\s+(.*)$", line)
        ol_m = re.match(r"^(\s*)\d+\.\s+(.*)$", line)
        if ul_m or ol_m:
            ordered = ol_m is not None
            tag = "ol" if ordered else "ul"
            base_indent = len((ol_m or ul_m).group(1))
            items: list[str] = []
            pattern = r"^(\s*)\d+\.\s+(.*)$" if ordered else r"^(\s*)[-*+]\s+(.*)$"

            while i < n:
                cur_line = lines[i]
                m = re.match(pattern, cur_line)
                if m and len(m.group(1)) == base_indent:
                    item_parts = [m.group(2)]
                    i += 1
                    while i < n:
                        nxt = lines[i]
                        if not nxt.strip():
                            if i + 1 < n and re.match(pattern, lines[i + 1]):
                                m2 = re.match(pattern, lines[i + 1])
                                if m2 and len(m2.group(1)) == base_indent:
                                    i += 1
                                    break
                            if i + 1 < n and len(lines[i + 1]) - len(lines[i + 1].lstrip()) > base_indent:
                                i += 1
                                continue
                            break
                        if re.match(pattern, nxt) and len(re.match(pattern, nxt).group(1)) == base_indent:
                            break
                        if len(nxt) - len(nxt.lstrip()) > base_indent:
                            item_parts.append(nxt.strip())
                            i += 1
                            continue
                        break
                    items.append(f"<li>{render_inline(' '.join(item_parts), page)}</li>")
                else:
                    break
            out.append(f"<{tag}>{''.join(items)}</{tag}>")
            continue

        # Paragraph
        para_lines = [stripped]
        i += 1
        while i < n and not starts_block(i):
            para_lines.append(lines[i].strip())
            i += 1
        out.append(f"<p>{render_inline(' '.join(para_lines), page)}</p>")

    return "\n".join(out), headings


def strip_for_search(md: str) -> str:
    text = re.sub(r"```.*?```", " ", md, flags=re.S)
    text = re.sub(r"`([^`]+)`", r"\1", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    text = re.sub(r"<[^>]+>", " ", text)
    text = re.sub(r"[#>*_|`]", " ", text)
    text = re.sub(r"\s+", " ", text).strip()
    return text


def render_sidebar(pages: list[Page], current: Page) -> str:
    """Render minimalist Rex-style sidebar with inline H2 tree under active page."""
    grouped: dict[str, list[Page]] = {s: [] for s in SECTION_ORDER}
    for p in pages:
        grouped.setdefault(p.section, []).append(p)

    blocks: list[str] = []
    for sec_idx, section in enumerate(SECTION_ORDER):
        sec_pages = grouped.get(section, [])
        if not sec_pages:
            continue
        items: list[str] = []
        for p in sec_pages:
            is_cur = p.slug == current.slug
            active = ' aria-current="page"' if is_cur else ""
            cls = "side-link is-active" if is_cur else "side-link"
            vt_id = p.slug or "overview"

            sub_toc = ""
            if is_cur and current.headings:
                sub_items = "".join(
                    f'<li><a class="side-sub-link" href="#{h.slug}" tabindex="0">{html.escape(h.text)}</a></li>'
                    for h in current.headings
                )
                sub_toc = f'<ul class="side-toc" id="toc-list" style="--vt:side-toc-{vt_id}">{sub_items}</ul>'

            items.append(
                f'<li><a class="{cls}" style="--vt:side-p-{vt_id}" href="{p.href_from(current)}"{active} tabindex="0">{html.escape(p.title)}</a>{sub_toc}</li>'
            )

        # Keep the first ("Start") group unlabeled for calm minimalism, just like Rex
        sec_slug = slugify(section, {})
        heading_id = f"side-sec-{sec_slug}"
        heading_html = (
            "" if sec_idx == 0 else f'<p class="side-heading" id="{heading_id}" style="--vt:side-h-{sec_slug}">{html.escape(section)}</p>'
        )
        list_aria = "" if sec_idx == 0 else f' aria-labelledby="{heading_id}"'
        blocks.append(f'<div class="side-group">{heading_html}<ul{list_aria}>{"".join(items)}</ul></div>')
    return "\n".join(blocks)


def render_pager(pages: list[Page], idx: int, current: Page) -> str:
    parts: list[str] = []
    if idx > 0:
        p = pages[idx - 1]
        parts.append(
            f'<a class="pager-link pager-prev" href="{p.href_from(current)}" tabindex="0">'
            '<span class="pager-dir">← Previous</span>'
            f'<span class="pager-title">{html.escape(p.title)}</span>'
            "</a>"
        )
    else:
        parts.append("<span></span>")

    if idx + 1 < len(pages):
        p = pages[idx + 1]
        parts.append(
            f'<a class="pager-link pager-next" href="{p.href_from(current)}" tabindex="0">'
            '<span class="pager-dir">Next →</span>'
            f'<span class="pager-title">{html.escape(p.title)}</span>'
            "</a>"
        )
    else:
        parts.append("<span></span>")

    return f'<nav class="pager" aria-label="Pagination">{"".join(parts)}</nav>'


def render_page_html(page: Page, pages: list[Page], idx: int, version: str, last_update: str) -> str:
    title_full = "Shoe Docs" if page.is_index else f"{page.title} · Shoe Docs"
    sidebar_html = render_sidebar(pages, page)
    pager_html = render_pager(pages, idx, page)
    site_root = page.site_root
    docs_root = page.docs_root
    base_dir = page.out_html.parent
    base_css_href = bust_url(f"{site_root}base.css", base_dir)
    docs_css_href = bust_url(f"{docs_root}docs.css", base_dir)
    theme_js_src = bust_url(f"{site_root}theme.js", base_dir)
    quake_js_src = bust_url(f"{site_root}quake.js", base_dir)
    docs_js_src = bust_url(f"{docs_root}docs.js", base_dir)
    og_h = asset_hash(SITE_DIR / "og.jpg")
    og_image_url = f"{SITE_CANONICAL}/og.jpg?v={og_h}" if og_h else f"{SITE_CANONICAL}/og.jpg"
    meta_html = (
        f'<span class="nav-meta" id="nav-meta">Last update: {html.escape(last_update)}</span>\n    '
        if last_update
        else ""
    )
    is_changelog = page.slug == "changelog"
    docs_nav_cls = "nav-link" if is_changelog else "nav-link is-active"
    docs_nav_cur = "" if is_changelog else ' aria-current="page"'
    chg_nav_cls = "nav-link nav-hide-sm is-active" if is_changelog else "nav-link nav-hide-sm"
    chg_nav_cur = ' aria-current="page"' if is_changelog else ""
    edit_href = page.edit_url or (
        f"https://github.com/gobijan/shoe/blob/main/macos/site/docs-src/{page.src_path.name}"
        if page.src_path is not None
        else "https://github.com/gobijan/shoe"
    )
    edit_label = page.edit_label or "Edit"

    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(title_full)}</title>
<meta name="description" content="{html.escape(page.description, quote=True)}">
<link rel="canonical" href="{html.escape(page.canonical_url, quote=True)}">
<link rel="alternate" type="text/markdown" href="{html.escape(page.md_href, quote=True)}">
<link rel="alternate" type="application/atom+xml" title="Shoe Changelog" href="{site_root}changelog.xml">
<link rel="icon" href="{site_root}favicon.svg" type="image/svg+xml">
<link rel="apple-touch-icon" href="{site_root}apple-touch-icon.png">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Shoe Docs">
<meta property="og:title" content="{html.escape(title_full, quote=True)}">
<meta property="og:description" content="{html.escape(page.description, quote=True)}">
<meta property="og:url" content="{html.escape(page.canonical_url, quote=True)}">
<meta property="og:image" content="{og_image_url}">
<meta property="og:image:type" content="image/jpeg">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="Shoe: The persistent terminal for Mac. Local and SSH sessions keep running when you quit, sleep, or switch networks.">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{html.escape(title_full, quote=True)}">
<meta name="twitter:description" content="{html.escape(page.description, quote=True)}">
<meta name="twitter:image" content="{og_image_url}">
<meta name="twitter:image:alt" content="Shoe: The persistent terminal for Mac. Local and SSH sessions keep running when you quit, sleep, or switch networks.">
<meta name="theme-color" content="#ffffff">
<script>
try {{
  var m = localStorage.getItem('shoe-site-mode');
  var sysDark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
  if (m === 'dark' || ((!m || m === 'system') && sysDark)) {{
    document.documentElement.setAttribute('data-mode', 'dark');
  }}
}} catch (e) {{}}
</script>
<link rel="stylesheet" href="{base_css_href}">
<link rel="stylesheet" href="{docs_css_href}">
</head>
<body data-site-root="{site_root}" data-docs-root="{docs_root}">

<a class="skip-link" href="#content" tabindex="0">Skip to content</a>

<nav class="nav" aria-label="Primary">
  <div class="nav-left">
    <button class="mode-btn docs-menu-btn" type="button" id="menu-open" aria-label="Open navigation" aria-expanded="false" aria-controls="sidebar">
      <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><line x1="4" y1="7" x2="20" y2="7"/><line x1="4" y1="12" x2="20" y2="12"/><line x1="4" y1="17" x2="20" y2="17"/></svg>
    </button>
    <button class="nav-brand" type="button" id="nav-quake" title="Open Quake terminal (`)" aria-label="Shoe: open Quake terminal">
      <img src="{site_root}favicon.svg" width="26" height="26" alt="">
      <span>Shoe</span>
    </button>
  </div>
  <div class="nav-right">
    {meta_html}<a class="nav-link" href="{site_root}" tabindex="0">Home</a>
    <a class="{docs_nav_cls}" href="{docs_root or './'}"{docs_nav_cur} tabindex="0">Docs</a>
    <a class="{chg_nav_cls}" href="{docs_root}changelog/"{chg_nav_cur} tabindex="0">Changelog</a>
    <a class="nav-link" href="https://github.com/gobijan/shoe" target="_blank" rel="noopener" tabindex="0">GitHub</a>
    <button class="mode-btn" type="button" id="mode-toggle" aria-label="Theme: System (auto)" title="Theme: System (auto)">
      <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 3a9 9 0 0 1 0 18z" fill="currentColor" stroke="none"/></svg>
    </button>
  </div>
</nav>

<div class="drawer-backdrop" id="drawer-backdrop" hidden></div>

<div class="docs-shell">
  <aside class="sidebar" id="sidebar" aria-label="Documentation navigation">
    <div class="sidebar-mobile-head">
      <span class="sidebar-mobile-title">Docs</span>
      <button class="mode-btn" type="button" id="menu-close" aria-label="Close navigation">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><line x1="6" y1="6" x2="18" y2="18"/><line x1="18" y1="6" x2="6" y2="18"/></svg>
      </button>
    </div>

    <button class="search-pill" type="button" id="search-open" aria-label="Search documentation">
      <svg width="13.5" height="13.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>
      <span class="search-pill-label">Search</span>
      <kbd>⌘K</kbd>
    </button>

    <nav class="side-nav" aria-label="Documentation sections">
      {sidebar_html}
    </nav>
  </aside>

  <main class="content" id="content" tabindex="-1">
    <article class="article">
      <h1>{html.escape(page.title)}</h1>
      <p class="lead">{html.escape(page.description)}</p>

      <div class="prose">
        {page.html_body}
      </div>

      {pager_html}

      <footer class="article-foot">
        <div class="foot-links">
          <a href="{html.escape(page.md_href, quote=True)}">Markdown</a>
          <span aria-hidden="true">·</span>
          <a href="{html.escape(edit_href, quote=True)}" target="_blank" rel="noopener">{html.escape(edit_label)}</a>
          <span aria-hidden="true">·</span>
          <a href="{docs_root}llms.txt">llms.txt</a>
        </div>
        <span class="foot-ver">Shoe v{html.escape(version)}</span>
      </footer>
    </article>
  </main>
</div>

<dialog class="search-dialog" id="search-dialog" aria-label="Search documentation">
  <div class="search-box">
    <div class="search-input-row">
      <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></svg>
      <input id="search-input" type="search" role="combobox" aria-autocomplete="list" aria-expanded="true" aria-controls="search-results" placeholder="Search documentation…" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false" aria-label="Search documentation">
      <kbd class="search-esc">Esc</kbd>
    </div>
    <p class="sr-only" id="search-status" aria-live="polite"></p>
    <ul class="search-results" id="search-results" role="listbox" aria-label="Search results"></ul>
  </div>
</dialog>
<span class="sr-only" id="docs-live" aria-live="polite"></span>

<script src="{theme_js_src}"></script>
<script src="{quake_js_src}"></script>
<script src="{docs_js_src}"></script>
</body>
</html>
"""


DOCS_CSS = r"""/* Docs layout & prose, built on Shoe's shared base.css tokens */

html { scroll-padding-top: 32px; }
body { font-size: 15px; line-height: 1.68; }
.docs-menu-btn { display: none; }

/* Per-item accordion View Transitions for the desktop sidebar (no overlapping full-sidebar snapshot) */
@media (min-width: 901px) {
  .search-pill { view-transition-name: side-search; view-transition-class: side-row; }
  .side-heading,
  .side-link { view-transition-name: var(--vt); view-transition-class: side-row; }
  .side-toc { view-transition-name: var(--vt); view-transition-class: side-toc; }
  .content { view-transition-name: docs-content; }
}
::view-transition-group(.side-row) {
  animation-duration: 240ms;
  animation-timing-function: cubic-bezier(0.22, 1, 0.36, 1);
}
::view-transition-old(.side-row),
::view-transition-new(.side-row) {
  height: 100%;
  width: 100%;
  object-fit: none;
  object-position: left center;
  animation-duration: 180ms;
  animation-timing-function: linear;
}
::view-transition-old(.side-row):only-child {
  mix-blend-mode: normal;
  animation: 150ms cubic-bezier(0.22, 1, 0.36, 1) both vt-fade-out;
}
::view-transition-new(.side-row):only-child {
  mix-blend-mode: normal;
  animation: 210ms cubic-bezier(0.22, 1, 0.36, 1) both vt-fade-in;
}
::view-transition-old(.side-toc) {
  mix-blend-mode: normal;
  animation: 110ms cubic-bezier(0.22, 1, 0.36, 1) both vt-toc-out;
}
::view-transition-new(.side-toc) {
  mix-blend-mode: normal;
  animation: 210ms cubic-bezier(0.22, 1, 0.36, 1) 45ms both vt-toc-in;
}
::view-transition-old(docs-content) {
  animation: 140ms cubic-bezier(0.22, 1, 0.36, 1) both vt-fade-out;
}
::view-transition-new(docs-content) {
  animation: 200ms cubic-bezier(0.22, 1, 0.36, 1) both vt-fade-in;
}
@keyframes vt-toc-out {
  from { opacity: 1; transform: translateY(0); }
  to { opacity: 0; transform: translateY(-4px); }
}
@keyframes vt-toc-in {
  from { opacity: 0; transform: translateY(-6px); }
  to { opacity: 1; transform: translateY(0); }
}

/* ---------- 2-COLUMN SHELL ---------- */
.docs-shell {
  max-width: 1120px;
  margin: 0 auto;
  padding: clamp(36px, 5vw, 60px) clamp(20px, 4.5vw, 48px) 96px;
  display: grid;
  grid-template-columns: 220px minmax(0, 660px);
  gap: clamp(36px, 6vw, 96px);
  align-items: start;
}

/* ---------- LEFT SIDEBAR ---------- */
.sidebar {
  position: sticky;
  top: 26px;
  max-height: calc(100vh - 52px);
  overflow-y: auto;
  scrollbar-width: none;
  padding: 6px 10px 16px 6px;
  margin: -6px 0 0 -6px;
}
.sidebar::-webkit-scrollbar { display: none; }
.sidebar-mobile-head { display: none; }

/* Hairline Search Pill */
.search-pill {
  width: 100%;
  height: 34px;
  padding: 0 12px;
  display: flex;
  align-items: center;
  gap: 8px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: transparent;
  color: var(--ink-3);
  font-size: 13px;
  cursor: pointer;
  scroll-margin-block: 16px;
  transition: border-color 0.15s ease, color 0.15s ease;
}
.search-pill:hover,
.search-pill:focus-visible {
  border-color: var(--line-strong);
  color: var(--ink);
}
.search-pill-label { flex: 1; text-align: left; }
.search-pill kbd {
  font-family: var(--sans);
  font-size: 11.5px;
  font-weight: 450;
  color: var(--ink-3);
}

/* Sidebar Navigation */
.side-nav { margin-top: 26px; }
.side-group { margin-bottom: 24px; }
.side-heading {
  margin: 0 0 8px;
  font-size: 13px;
  font-weight: 400;
  line-height: 1.4;
  color: var(--ink-3);
}
.side-group > ul {
  list-style: none;
  margin: 0;
  padding: 0;
}
.side-link {
  display: block;
  padding: 3.5px 6px;
  margin-inline: -6px;
  border-radius: 6px;
  font-size: 14px;
  line-height: 1.45;
  color: var(--ink-2);
  scroll-margin-block: 20px;
  transition: color 0.12s ease;
}
.side-link:hover,
.side-link:focus-visible { color: var(--ink); }
.side-link.is-active {
  color: var(--ink);
  font-weight: 500;
}

/* Inline On-Page TOC tree */
.side-toc {
  list-style: none;
  margin: 3px 0 8px 6px;
  padding: 0;
  position: relative;
}
.side-toc li {
  position: relative;
  padding-left: 14px;
}
.side-toc li::before {
  content: "";
  position: absolute;
  left: 0;
  top: 0;
  bottom: 0;
  width: 1px;
  background: var(--line);
}
.side-toc li:last-child::before {
  bottom: auto;
  height: 12px;
}
.side-toc li::after {
  content: "";
  position: absolute;
  left: 0;
  top: 12px;
  width: 8px;
  height: 1px;
  background: var(--line);
}
.side-sub-link {
  display: block;
  padding: 3px 6px;
  margin-inline: -6px;
  border-radius: 6px;
  font-size: 12.5px;
  line-height: 1.4;
  color: var(--ink-3);
  scroll-margin-block: 20px;
  transition: color 0.12s ease;
}
.side-sub-link:hover,
.side-sub-link:focus-visible,
.side-sub-link.is-active {
  color: var(--ink);
}

/* ---------- MAIN ARTICLE ---------- */
.content { min-width: 0; }

.article h1 {
  margin: 0 0 18px;
  font-size: clamp(28px, 3.2vw, 34px);
  font-weight: 650;
  line-height: 1.15;
  letter-spacing: -0.03em;
  color: var(--ink);
}
.lead {
  margin: 0 0 22px;
  font-size: 16px;
  line-height: 1.65;
  color: var(--ink-2);
}

/* ---------- PROSE ---------- */
.prose > :first-child { margin-top: 0; }
.prose h2 {
  margin: 44px 0 14px;
  font-size: 18px;
  font-weight: 600;
  line-height: 1.3;
  letter-spacing: -0.02em;
  color: var(--ink);
}
.prose h3 {
  margin: 30px 0 10px;
  font-size: 15.5px;
  font-weight: 600;
  line-height: 1.35;
  letter-spacing: -0.01em;
  color: var(--ink);
}
.prose h4 {
  margin: 22px 0 8px;
  font-size: 14.5px;
  font-weight: 600;
  color: var(--ink);
}
.prose .anchor {
  margin-left: 7px;
  color: var(--ink-3);
  font-weight: 400;
  opacity: 0;
  text-decoration: none !important;
  transition: opacity 0.12s ease, color 0.12s ease;
}
.prose h2:hover .anchor,
.prose h3:hover .anchor,
.prose h4:hover .anchor,
.prose .anchor:focus-visible {
  opacity: 1;
}
.prose .anchor:hover { color: var(--ink); }

.prose p { margin: 0 0 18px; color: var(--ink-2); }
.prose strong { color: var(--ink); font-weight: 550; }
.prose ul, .prose ol {
  margin: 0 0 20px;
  padding-left: 20px;
}
.prose li { margin: 8px 0; color: var(--ink-2); }
.prose li::marker { color: var(--ink-3); }

/* Editorial monochrome links with understated underline */
.prose a:not(.anchor) {
  color: var(--ink);
  text-decoration: underline;
  text-underline-offset: 3.5px;
  text-decoration-thickness: 1px;
  text-decoration-color: var(--line-strong);
  transition: text-decoration-color 0.15s ease;
}
.prose a:not(.anchor):hover {
  text-decoration-color: var(--ink);
}

.prose hr {
  border: 0;
  border-top: 1px solid var(--line);
  margin: 34px 0;
}

/* Inline code & kbd */
.prose code {
  font-size: 0.85em;
  color: var(--ink);
  background: var(--surface);
  border: 1px solid var(--line);
  border-radius: 5px;
  padding: 1.5px 5.5px;
}
.prose pre code {
  background: transparent;
  border: 0;
  border-radius: 0;
  padding: 0;
  font-size: 13px;
  color: var(--ink);
}
.prose kbd {
  display: inline-block;
  font-size: 12px;
  font-weight: 500;
  line-height: 1.25;
  padding: 1.5px 5.5px;
  border-radius: 5px;
  background: var(--surface);
  border: 1px solid var(--line);
  color: var(--ink);
  white-space: nowrap;
}

/* Minimal code blocks (floating hover copy button) */
.code-block {
  position: relative;
  margin: 20px 0 24px;
  border-radius: 10px;
  background: var(--surface);
  border: 1px solid var(--line);
}
.code-block pre {
  margin: 0;
  padding: 15px 18px;
  overflow-x: auto;
  line-height: 1.6;
}
.code-copy {
  position: absolute;
  top: 9px;
  right: 9px;
  font-size: 11.5px;
  font-weight: 500;
  color: var(--ink-3);
  background: var(--page-bg);
  border: 1px solid var(--line);
  border-radius: 6px;
  padding: 2.5px 8px;
  cursor: pointer;
  opacity: 0;
  transition: opacity 0.14s ease, color 0.12s ease, border-color 0.12s ease;
}
.code-block:hover .code-copy,
.code-block:focus-within .code-copy,
.code-copy.is-copied {
  opacity: 1;
}
.code-copy:hover {
  color: var(--ink);
  border-color: var(--line-strong);
}

/* Editorial tables: hairline horizontal rules only, matching Shoe specs */
.table-wrap {
  margin: 22px 0 28px;
  overflow-x: auto;
}
.prose table {
  width: 100%;
  border-collapse: collapse;
  font-size: 13.5px;
  line-height: 1.55;
}
.prose th, .prose td {
  padding: 10px 16px 10px 0;
  text-align: left;
  border-bottom: 1px solid var(--line);
  vertical-align: top;
}
.prose th:last-child, .prose td:last-child { padding-right: 0; }
.prose thead th {
  font-size: 12px;
  font-weight: 500;
  color: var(--ink-3);
  white-space: nowrap;
}
.prose tbody td:first-child { color: var(--ink); }
.prose td code { font-size: 12px; white-space: nowrap; }

/* Restraint callouts & blockquotes */
.prose blockquote,
.callout {
  margin: 22px 0 24px;
  padding: 2px 0 2px 16px;
  border-left: 1.5px solid var(--line-strong);
}
.callout-label {
  margin: 0 0 4px !important;
  font-size: 12.5px;
  font-weight: 600;
  color: var(--ink);
}
.callout-body > :last-child,
.prose blockquote > :last-child { margin-bottom: 0; }

.prose .doc-figure {
  margin: 24px -16px 28px;
}
.prose .doc-figure img {
  width: 100%;
  height: auto;
  border-radius: 10px;
}
.prose .doc-figure figcaption {
  margin-top: 8px;
  padding: 0 16px;
  font-size: 12.5px;
  color: var(--ink-3);
  text-align: center;
}
@media (max-width: 720px) {
  .prose .doc-figure { margin: 20px 0 24px; }
  .prose .doc-figure figcaption { padding: 0; }
}
.callout-body p { font-size: 14px; color: var(--ink-2); }

/* ---------- CHANGELOG ---------- */
.changelog-bar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px 16px;
  padding-bottom: 20px;
  margin-bottom: 24px;
  border-bottom: 1px solid var(--line);
  font-size: 13.5px;
  color: var(--ink-3);
}
.changelog-bar strong { color: var(--ink-2); font-weight: 550; }
.changelog-bar code { white-space: nowrap; }
.changelog-bar-links {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  white-space: nowrap;
}
.release + .release {
  margin-top: 32px;
  padding-top: 28px;
  border-top: 1px solid var(--line);
}
.release-head {
  display: flex;
  flex-wrap: wrap;
  align-items: baseline;
  justify-content: space-between;
  gap: 6px 16px;
  margin-bottom: 12px;
}
.release-title {
  display: inline-flex;
  align-items: center;
  gap: 10px;
}
.prose .release-head h2 {
  margin: 0;
  font-family: var(--mono);
  font-size: 17px;
  font-weight: 600;
  letter-spacing: -0.02em;
}
.release-badge {
  display: inline-flex;
  align-items: center;
  padding: 1.5px 7px;
  border-radius: 999px;
  border: 1px solid var(--line-strong);
  background: var(--surface);
  font-family: var(--mono);
  font-size: 11px;
  font-weight: 500;
  line-height: 1.35;
  color: var(--ink-2);
}
.release-meta {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  font-size: 13px;
  font-variant-numeric: tabular-nums;
  color: var(--ink-3);
}
.prose .release-meta a {
  color: var(--ink-3);
  text-decoration: none;
  transition: color 0.12s ease;
}
.prose .release-meta a:hover { color: var(--ink); }
.release-body > :first-child { margin-top: 0; }
.release-body > :last-child { margin-bottom: 0; }

/* Minimal Pagination */
.pager {
  margin-top: 56px;
  padding-top: 24px;
  border-top: 1px solid var(--line);
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 24px;
}
.pager-link {
  display: flex;
  flex-direction: column;
  gap: 3px;
}
.pager-next { text-align: right; }
.pager-dir {
  font-size: 12px;
  color: var(--ink-3);
}
.pager-title {
  font-size: 14.5px;
  font-weight: 500;
  color: var(--ink-2);
  transition: color 0.12s ease;
}
.pager-link:hover .pager-title { color: var(--ink); }

.article-foot {
  margin-top: 36px;
  padding-top: 18px;
  border-top: 1px solid var(--line);
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  font-size: 12.5px;
  color: var(--ink-3);
}
.foot-links {
  display: flex;
  align-items: center;
  gap: 8px;
}
.foot-links a:hover { color: var(--ink); }
.foot-ver { font-family: var(--mono); font-size: 11.5px; }

/* ---------- SEARCH MODAL ---------- */
.search-dialog {
  width: min(540px, calc(100vw - 24px));
  margin: min(14vh, 112px) auto auto;
  padding: 0;
  border: 1px solid var(--line-strong);
  border-radius: 14px;
  background: var(--page-bg);
  color: var(--ink);
  box-shadow: 0 28px 70px -18px rgba(0, 0, 0, 0.45);
}
.search-dialog::backdrop {
  background: rgba(0, 0, 0, 0.5);
  backdrop-filter: blur(4px);
  -webkit-backdrop-filter: blur(4px);
}
.search-input-row {
  display: flex;
  align-items: center;
  gap: 10px;
  padding: 13px 16px;
  border-bottom: 1px solid var(--line);
  color: var(--ink-3);
}
.search-input-row input {
  flex: 1;
  min-width: 0;
  border: 0;
  background: transparent;
  outline: none;
  font-size: 15px;
  color: var(--ink);
}
.search-input-row input:focus-visible { outline: none; }
.search-esc {
  font-size: 11px;
  padding: 1.5px 6px;
  border: 1px solid var(--line);
  border-radius: 5px;
  color: var(--ink-3);
}
.search-results {
  list-style: none;
  margin: 0;
  padding: 6px;
  max-height: 360px;
  overflow-y: auto;
}
.search-item a {
  display: block;
  padding: 9px 12px;
  border-radius: 8px;
}
.search-item.is-selected a,
.search-item a:hover {
  background: var(--surface);
}
.search-item-title {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 10px;
  font-size: 14px;
  font-weight: 500;
  color: var(--ink);
}
.search-item-sec {
  font-size: 12px;
  font-weight: 400;
  color: var(--ink-3);
}
.search-item-desc {
  margin: 2px 0 0;
  font-size: 12.5px;
  line-height: 1.45;
  color: var(--ink-2);
}
.search-empty {
  padding: 26px 12px;
  text-align: center;
  font-size: 13.5px;
  color: var(--ink-3);
}

/* ---------- RESPONSIVE ---------- */
@media (max-width: 860px) {
  .docs-menu-btn { display: inline-flex; }
  .docs-shell {
    grid-template-columns: minmax(0, 1fr);
    gap: 0;
    padding-top: 28px;
  }
  .sidebar {
    position: fixed;
    top: 0;
    left: 0;
    z-index: 60;
    width: min(296px, 84vw);
    height: 100vh;
    max-height: none;
    margin: 0;
    padding: 20px 18px 28px;
    background: var(--page-bg);
    border-right: 1px solid var(--line);
    transform: translateX(-104%);
    transition: transform 0.2s cubic-bezier(0.2, 0.8, 0.2, 1);
  }
  .sidebar.is-open { transform: translateX(0); }
  .sidebar-mobile-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 16px;
  }
  .sidebar-mobile-title {
    font-size: 14px;
    font-weight: 600;
    color: var(--ink);
  }
  .drawer-backdrop {
    position: fixed;
    inset: 0;
    z-index: 50;
    background: rgba(0, 0, 0, 0.45);
  }
}
"""


DOCS_JS = r"""(function () {
  var root = document.body.getAttribute('data-docs-root') || '';

  /* ---------- MOBILE DRAWER ---------- */
  var sidebar = document.getElementById('sidebar');
  var backdrop = document.getElementById('drawer-backdrop');
  var openBtn = document.getElementById('menu-open');
  var closeBtn = document.getElementById('menu-close');
  var liveEl = document.getElementById('docs-live');

  function setDrawer(open, restoreFocus) {
    if (!sidebar) return;
    var wasOpen = sidebar.classList.contains('is-open');
    sidebar.classList.toggle('is-open', open);
    if (backdrop) backdrop.hidden = !open;
    if (openBtn) openBtn.setAttribute('aria-expanded', open ? 'true' : 'false');
    document.body.style.overflow = open ? 'hidden' : '';
    if (open && closeBtn) closeBtn.focus();
    else if (!open && wasOpen && restoreFocus && openBtn) openBtn.focus();
  }
  if (openBtn) openBtn.addEventListener('click', function () { setDrawer(true, false); });
  if (closeBtn) closeBtn.addEventListener('click', function () { setDrawer(false, true); });
  if (backdrop) backdrop.addEventListener('click', function () { setDrawer(false, true); });

  /* ---------- SIDEBAR KEYBOARD NAVIGATION (ArrowUp / ArrowDown / Home / End) ---------- */
  if (sidebar) {
    sidebar.addEventListener('keydown', function (e) {
      if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp' && e.key !== 'Home' && e.key !== 'End') return;
      var items = Array.prototype.slice.call(
        sidebar.querySelectorAll('#search-open, .side-link, .side-sub-link')
      ).filter(function (el) { return el.offsetParent !== null; });
      var idx = items.indexOf(document.activeElement);
      if (idx === -1 || !items.length) return;
      e.preventDefault();
      var next = idx;
      if (e.key === 'ArrowDown') next = (idx + 1) % items.length;
      else if (e.key === 'ArrowUp') next = (idx - 1 + items.length) % items.length;
      else if (e.key === 'Home') next = 0;
      else if (e.key === 'End') next = items.length - 1;
      items[next].focus();
      items[next].scrollIntoView({ block: 'nearest' });
    });
  }

  /* ---------- COPY CODE BUTTONS ---------- */
  document.querySelectorAll('.code-copy').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var block = btn.closest('.code-block');
      var code = block && block.querySelector('pre code');
      if (!code || !navigator.clipboard) return;
      navigator.clipboard.writeText(code.textContent || '').then(function () {
        var orig = btn.textContent;
        btn.textContent = 'Copied';
        btn.classList.add('is-copied');
        if (liveEl) liveEl.textContent = 'Code copied to clipboard';
        setTimeout(function () {
          btn.textContent = orig;
          btn.classList.remove('is-copied');
        }, 1400);
      });
    });
  });

  /* ---------- INLINE SIDEBAR TOC SCROLL SPY ---------- */
  var tocLinks = Array.prototype.slice.call(document.querySelectorAll('#toc-list a'));
  if (tocLinks.length > 0) {
    var targets = tocLinks.map(function (a) {
      var id = a.getAttribute('href').slice(1);
      return { link: a, el: document.getElementById(id) };
    }).filter(function (t) { return t.el; });

    function updateToc() {
      var y = window.scrollY + 120;
      var active = targets[0];
      for (var i = 0; i < targets.length; i++) {
        if (targets[i].el.offsetTop <= y) active = targets[i];
      }
      tocLinks.forEach(function (a) { a.classList.remove('is-active'); });
      if (active) active.link.classList.add('is-active');
    }
    window.addEventListener('scroll', updateToc, { passive: true });
    updateToc();
  }

  /* ---------- CLIENT-SIDE SEARCH (Cmd+K / / / ?search=1) ---------- */
  var dialog = document.getElementById('search-dialog');
  var searchBtn = document.getElementById('search-open');
  var searchInput = document.getElementById('search-input');
  var resultsEl = document.getElementById('search-results');
  var searchStatus = document.getElementById('search-status');
  var lastFocused = null;
  var indexData = null;
  var selectedIdx = 0;
  var currentMatches = [];

  function loadIndex() {
    if (indexData) return Promise.resolve(indexData);
    return fetch(root + 'search.json?v=__SEARCH_V__')
      .then(function (r) { return r.json(); })
      .then(function (data) { indexData = data; return data; })
      .catch(function () { return []; });
  }

  function escapeHtml(s) {
    return s.replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }

  function renderResults(query) {
    if (!resultsEl || !indexData) return;
    var q = (query || '').trim().toLowerCase();
    var terms = q ? q.split(/\s+/) : [];
    var scored = [];

    for (var i = 0; i < indexData.length; i++) {
      var doc = indexData[i];
      if (!terms.length) {
        scored.push({ doc: doc, score: 1, snippet: doc.description });
        continue;
      }
      var titleL = doc.title.toLowerCase();
      var headsL = (doc.headings || []).join(' ').toLowerCase();
      var bodyL = (doc.text || '').toLowerCase();
      var score = 0;
      var allMatch = true;

      for (var t = 0; t < terms.length; t++) {
        var term = terms[t];
        var hit = false;
        if (titleL.indexOf(term) !== -1) { score += 10; hit = true; }
        if (headsL.indexOf(term) !== -1) { score += 6; hit = true; }
        if (bodyL.indexOf(term) !== -1) { score += 2; hit = true; }
        if (!hit) { allMatch = false; break; }
      }
      if (allMatch) {
        var snippet = doc.description;
        var pos = bodyL.indexOf(terms[0]);
        if (pos !== -1) {
          var start = Math.max(0, pos - 48);
          var end = Math.min(doc.text.length, pos + 110);
          snippet = (start > 0 ? '…' : '') + doc.text.slice(start, end).trim() + (end < doc.text.length ? '…' : '');
        }
        scored.push({ doc: doc, score: score, snippet: snippet });
      }
    }

    scored.sort(function (a, b) { return b.score - a.score; });
    currentMatches = scored.slice(0, 10);
    selectedIdx = 0;

    if (!currentMatches.length) {
      resultsEl.innerHTML = '<li class="search-empty" role="presentation">No matching documentation pages.</li>';
      if (searchInput) searchInput.removeAttribute('aria-activedescendant');
      if (searchStatus) searchStatus.textContent = 'No matching documentation pages.';
      return;
    }

    if (searchStatus) {
      searchStatus.textContent = currentMatches.length + (currentMatches.length === 1 ? ' result' : ' results');
    }

    resultsEl.innerHTML = currentMatches.map(function (m, idx) {
      var href = root + (m.doc.slug ? m.doc.slug + '/' : '');
      var cls = idx === 0 ? 'search-item is-selected' : 'search-item';
      return (
        '<li id="search-opt-' + idx + '" class="' + cls + '" role="option" aria-selected="' + (idx === 0 ? 'true' : 'false') + '">' +
        '<a href="' + href + '" tabindex="-1">' +
        '<div class="search-item-title">' +
        '<span>' + escapeHtml(m.doc.title) + '</span>' +
        '<span class="search-item-sec">' + escapeHtml(m.doc.section) + '</span>' +
        '</div>' +
        '<p class="search-item-desc">' + escapeHtml(m.snippet) + '</p>' +
        '</a></li>'
      );
    }).join('');
    if (searchInput) searchInput.setAttribute('aria-activedescendant', 'search-opt-0');
  }

  function updateSelection() {
    if (!resultsEl) return;
    var items = resultsEl.querySelectorAll('.search-item');
    items.forEach(function (li, idx) {
      var sel = idx === selectedIdx;
      li.classList.toggle('is-selected', sel);
      li.setAttribute('aria-selected', sel ? 'true' : 'false');
      if (sel) {
        li.scrollIntoView({ block: 'nearest' });
        if (searchInput) searchInput.setAttribute('aria-activedescendant', li.id);
      }
    });
  }

  function openSearch(initialQuery) {
    if (!dialog) return;
    lastFocused = document.activeElement;
    setDrawer(false, false);
    if (!dialog.open) dialog.showModal();
    if (searchInput) {
      searchInput.value = initialQuery || '';
      searchInput.focus();
    }
    loadIndex().then(function () { renderResults(initialQuery || ''); });
  }

  if (searchBtn) searchBtn.addEventListener('click', function () { openSearch(''); });
  if (dialog) {
    dialog.addEventListener('click', function (e) {
      if (e.target === dialog) dialog.close();
    });
    dialog.addEventListener('close', function () {
      if (lastFocused && typeof lastFocused.focus === 'function') lastFocused.focus();
    });
  }
  if (searchInput) {
    searchInput.addEventListener('input', function () {
      renderResults(searchInput.value);
    });
    searchInput.addEventListener('keydown', function (e) {
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        if (currentMatches.length) {
          selectedIdx = (selectedIdx + 1) % currentMatches.length;
          updateSelection();
        }
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        if (currentMatches.length) {
          selectedIdx = (selectedIdx - 1 + currentMatches.length) % currentMatches.length;
          updateSelection();
        }
      } else if (e.key === 'Enter') {
        var sel = resultsEl && resultsEl.querySelector('.search-item.is-selected a');
        if (sel) {
          e.preventDefault();
          window.location.href = sel.getAttribute('href');
        }
      }
    });
  }

  document.addEventListener('keydown', function (e) {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (dialog && dialog.open) dialog.close();
      else openSearch('');
    } else if (e.key === '/' && !e.metaKey && !e.ctrlKey && !e.altKey) {
      var tag = (document.activeElement && document.activeElement.tagName) || '';
      if (tag !== 'INPUT' && tag !== 'TEXTAREA' && (!dialog || !dialog.open)) {
        e.preventDefault();
        openSearch('');
      }
    } else if (e.key === 'Escape') {
      setDrawer(false, true);
    }
  });

  /* Support opening search directly via ?search=1 or ?q=... (used by Shoe's Help menu) */
  try {
    var params = new URLSearchParams(window.location.search);
    if (params.has('search') || params.has('q')) {
      openSearch(params.get('q') || '');
    }
  } catch (e) {}
})();
"""


def build(fetch_releases: bool = False, update_releases: bool = False) -> list[Page]:
    if not SRC_DIR.is_dir():
        sys.exit(f"error: {SRC_DIR} does not exist")

    version = read_shoe_version()
    last_update = read_last_update()
    pages: list[Page] = []

    for md_path in sorted(SRC_DIR.glob("*.md")):
        raw = md_path.read_text("utf-8")
        meta, body = parse_frontmatter(raw, md_path)
        stem = md_path.stem
        slug = "" if stem == "index" else meta.get("slug", stem)
        section = meta.get("section", "Start")
        order = int(meta.get("order", "99"))
        title = meta["title"]
        description = meta.get("description", "")
        pages.append(
            Page(
                src_path=md_path,
                slug=slug,
                title=title,
                description=description,
                section=section,
                order=order,
                raw_markdown=raw,
                body_markdown=body,
            )
        )

    releases = load_releases(fetch=fetch_releases, update_cache=update_releases)
    changelog_page, rendered_releases = build_changelog_page(releases)
    pages.append(changelog_page)

    sec_rank = {name: idx for idx, name in enumerate(SECTION_ORDER)}
    pages.sort(key=lambda p: (sec_rank.get(p.section, 99), p.order, p.title))

    if OUT_DIR.exists():
        shutil.rmtree(OUT_DIR)
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    for p in pages:
        if not p.html_body:
            p.html_body, p.headings = render_markdown(p.body_markdown, p)
            p.plain_text = strip_for_search(p.body_markdown)

    _ASSET_HASH_CACHE.clear()
    (OUT_DIR / "docs.css").write_text(DOCS_CSS, "utf-8")
    CHANGELOG_XML.write_text(render_atom_feed(rendered_releases), "utf-8")

    # Build search index + llms files first so docs.js and HTML get final content hashes
    search_index = []
    llms_lines = [
        "# Shoe",
        "",
        "> Shoe is a fast, native macOS persistent terminal emulator and multiplexer built on foot's terminal core.",
        f"> Version: v{version}",
        f"> Full documentation in one file: {CANONICAL_BASE}/llms-full.txt",
        "",
    ]
    full_md_sections = [
        f"# Shoe Documentation (v{version})",
        "",
        "> Shoe is a fast, native macOS persistent terminal emulator and multiplexer built on foot's terminal core.",
        f"> Source: {CANONICAL_BASE}/",
        "",
    ]
    current_section = None

    for p in pages:
        md_out = f"# {p.title}\n\n{p.description}\n\n{p.body_markdown.strip()}\n"
        p.out_md.parent.mkdir(parents=True, exist_ok=True)
        p.out_md.write_text(md_out, "utf-8")

        search_index.append(
            {
                "slug": p.slug,
                "title": p.title,
                "section": p.section,
                "description": p.description,
                "headings": [h.text for h in p.headings],
                "text": p.plain_text,
            }
        )

        if p.section != current_section:
            if current_section is not None:
                llms_lines.append("")
            current_section = p.section
            llms_lines.append(f"## {p.section}")
            llms_lines.append("")
        md_url = f"{CANONICAL_BASE}/index.md" if p.is_index else f"{CANONICAL_BASE}/{p.slug}.md"
        llms_lines.append(f"- [{p.title}]({md_url}): {p.description}")

        full_md_sections.append("---")
        full_md_sections.append("")
        full_md_sections.append(f"<!-- {p.canonical_url} -->")
        full_md_sections.append(md_out.strip())
        full_md_sections.append("")

    llms_lines.append("")
    llms_text = "\n".join(llms_lines)
    full_md_text = "\n".join(full_md_sections)

    search_json_path = OUT_DIR / "search.json"
    search_json_path.write_text(json.dumps(search_index, ensure_ascii=False), "utf-8")
    (OUT_DIR / "docs.js").write_text(DOCS_JS.replace("__SEARCH_V__", asset_hash(search_json_path)), "utf-8")

    for idx, p in enumerate(pages):
        p.out_html.parent.mkdir(parents=True, exist_ok=True)
        p.out_html.write_text(render_page_html(p, pages, idx, version, last_update), "utf-8")

    (OUT_DIR / "llms.txt").write_text(llms_text, "utf-8")
    (OUT_DIR / "llms-full.txt").write_text(full_md_text, "utf-8")
    (SITE_DIR / "llms.txt").write_text(llms_text, "utf-8")
    (SITE_DIR / "llms-full.txt").write_text(full_md_text, "utf-8")

    print(f"Built {len(pages)} docs pages in {OUT_DIR.relative_to(REPO_ROOT)}")
    return pages


def check(pages: list[Page]) -> None:
    """Verify docs against source code (drift checks) and validate generated HTML/links."""
    errors: list[str] = []

    # 1. Settings drift: every macos-* option in config.c must be in configuration.md
    config_c = REPO_ROOT / "config.c"
    conf_md = SRC_DIR / "configuration.md"
    if config_c.exists() and conf_md.exists():
        code_opts = set(re.findall(r'streq\(key,\s*"(macos-[a-z0-9-]+)"\)', config_c.read_text("utf-8")))
        doc_opts = set(re.findall(r"`(macos-[a-z0-9-]+)`", conf_md.read_text("utf-8"))) - {"macos-shortcuts"}
        for missing in sorted(code_opts - doc_opts):
            errors.append(f"settings drift: {missing} is in config.c but missing from docs-src/configuration.md")
        for extra in sorted(doc_opts - code_opts):
            errors.append(f"settings drift: {extra} is in docs-src/configuration.md but not in config.c")

    # 2. CLI drift: every `shoe @` subcommand in control-client.c usage must be in cli.md
    ctrl_c = REPO_ROOT / "macos" / "control-client.c"
    cli_md = SRC_DIR / "cli.md"
    if ctrl_c.exists() and cli_md.exists():
        ctrl_text = ctrl_c.read_text("utf-8")
        usage_blocks = re.findall(r'static const char usage(?:_more)?\[\]\s*=(.*?);', ctrl_text, re.S)
        usage_str = "\n".join(re.findall(r'"((?:[^"\\]|\\.)*)"', "\n".join(usage_blocks)))
        usage_str = usage_str.replace("\\n", "\n")
        cmd_section = usage_str.split("Options:", 1)[0]
        code_cmds = set(re.findall(r"^  ([a-z][a-z-]+)\b", cmd_section, re.M))
        cli_text = cli_md.read_text("utf-8")
        for cmd in sorted(code_cmds):
            if not re.search(rf"`(?:shoe @ )?{re.escape(cmd)}\b", cli_text):
                errors.append(f"CLI drift: `shoe @ {cmd}` is in macos/control-client.c but missing from docs-src/cli.md")

    # 3. Help menu URL drift: every docs URL in macos/app.m must exist in generated docs/
    app_m = REPO_ROOT / "macos" / "app.m"
    if app_m.exists():
        for rel in re.findall(r"https://screenisland\.com/shoe/docs/([^\"?#]*)", app_m.read_text("utf-8")):
            target = (OUT_DIR / rel).resolve()
            if target.is_dir():
                target = target / "index.html"
            if not target.exists():
                errors.append(f"Help menu drift: docs/{rel} referenced in macos/app.m does not exist")

    # 4. Generated HTML links, anchors, tables, prose, and assets
    all_html = [INDEX_HTML] + sorted(OUT_DIR.rglob("*.html"))
    ids_by_file = {
        f.resolve(): set(re.findall(r'id="([^"]+)"', f.read_text("utf-8")))
        for f in all_html
        if f.exists()
    }
    for f in all_html:
        if not f.exists():
            continue
        text = f.read_text("utf-8")
        is_doc = OUT_DIR.resolve() in f.resolve().parents
        if is_doc:
            m = re.search(r'<div class="prose">(.*?)</div>\s*<nav class="pager"', text, re.S)
            if not m:
                errors.append(f"{f.relative_to(REPO_ROOT)}: prose container missing")
            else:
                prose_no_code = re.sub(r"<(pre|code|kbd)>.*?</\1>", "", m.group(1), flags=re.S)
                for pat, label in [(r"\*\*", "unrendered **"), (r"\]\(", "unrendered link"), (r"`", "stray backtick")]:
                    if re.search(pat, prose_no_code):
                        errors.append(f"{f.relative_to(REPO_ROOT)}: {label} in prose")
            for tbl in re.findall(r"<table>(.*?)</table>", text, re.S):
                th_count = len(re.findall(r"<th\b", tbl))
                for tbody in re.findall(r"<tbody>(.*?)</tbody>", tbl, re.S):
                    for row in re.findall(r"<tr>(.*?)</tr>", tbody, re.S):
                        td_count = len(re.findall(r"<td\b", row))
                        if td_count != th_count:
                            errors.append(f"{f.relative_to(REPO_ROOT)}: table row has {td_count} cols (expected {th_count})")

        for attr in re.findall(r'(?:href|src)="([^"]+)"', text):
            if attr.startswith(("http://", "https://", "mailto:")):
                continue
            if attr.startswith("#"):
                aid = attr[1:]
                if aid and aid not in ids_by_file[f.resolve()]:
                    errors.append(f"{f.relative_to(REPO_ROOT)}: broken anchor #{aid}")
                continue
            path_part, _, frag = attr.partition("#")
            path_part = path_part.split("?", 1)[0]
            if not path_part:
                continue
            target = (f.parent / path_part).resolve()
            if target.is_dir():
                target = target / "index.html"
            if not target.exists():
                errors.append(f"{f.relative_to(REPO_ROOT)}: missing target for {attr}")
            elif frag and target.suffix == ".html" and target in ids_by_file:
                if frag not in ids_by_file[target]:
                    errors.append(f"{f.relative_to(REPO_ROOT)}: missing anchor #{frag} in {target.relative_to(REPO_ROOT)}")

    # 5. Required LLM, feed & search outputs + zero em-dashes in docs sources
    for req in [
        OUT_DIR / "llms.txt",
        OUT_DIR / "llms-full.txt",
        SITE_DIR / "llms.txt",
        SITE_DIR / "llms-full.txt",
        OUT_DIR / "search.json",
        OUT_DIR / "changelog" / "index.html",
        CHANGELOG_XML,
    ]:
        if not req.exists() or req.stat().st_size == 0:
            errors.append(f"missing or empty generated file: {req.relative_to(REPO_ROOT)}")

    if CHANGELOG_XML.exists():
        try:
            ET.fromstring(CHANGELOG_XML.read_text("utf-8"))
        except ET.ParseError as exc:
            errors.append(f"invalid XML in {CHANGELOG_XML.relative_to(REPO_ROOT)}: {exc}")

    for md in sorted(SRC_DIR.glob("*.md")):
        if "\u2014" in md.read_text("utf-8"):
            errors.append(f"style check: em-dash found in {md.relative_to(REPO_ROOT)}")

    if errors:
        print("Docs check failed:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        sys.exit(1)

    print(f"Docs check passed ({len(pages)} pages, settings, CLI, Help URLs, links & assets).")


if __name__ == "__main__":
    cli_args = set(sys.argv[1:])
    built_pages = build(
        fetch_releases="--fetch-releases" in cli_args,
        update_releases="--update-releases" in cli_args,
    )
    if "--bust-index" in cli_args:
        bust_index_html()
    if "--check" in cli_args:
        check(built_pages)

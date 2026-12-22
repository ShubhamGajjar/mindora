#!/usr/bin/env python3
"""Turns the DMG's Read Me (Markdown: headings, lists, bold, code, links) into an RTF that
TextEdit opens nicely: Markdown to simple HTML here, then macOS's `textutil` to RTF.
Usage: readme-to-rtf.py <ReadMe.md> <out.rtf>"""
import html
import re
import subprocess
import sys
import tempfile


def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*([^*]+)\*\*", r"<b>\1</b>", text)
    text = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", r'<a href="\2">\1</a>', text)
    return text


def convert(markdown):
    out = ['<html><head><meta charset="utf-8"><style>'
           'body{font-family:-apple-system,"Helvetica Neue";font-size:13px;line-height:1.45}'
           'h1{font-size:22px} h2{font-size:15px;margin-top:14px} code{font-family:Menlo;font-size:12px}'
           'pre{background:#f2f3f5;padding:8px}'
           '</style></head><body>']
    in_list = None
    in_code = False
    for raw in markdown.splitlines():
        line = raw.rstrip()
        # Fenced code (the Terminal fallback): kept as typed, in a fixed-width font.
        if line.strip().startswith("```"):
            if in_list:
                out.append(f"</{in_list}>")
                in_list = None
            out.append("</code></pre>" if in_code else "<pre><code>")
            in_code = not in_code
            continue
        if in_code:
            out.append(html.escape(raw, quote=False))
            continue
        if line.strip().startswith("<!--"):
            continue  # Notes for whoever edits the file.
        ordered = re.match(r"^\s*\d+\.\s+(.*)", line)
        bullet = re.match(r"^\s*[-*]\s+(.*)", line)
        kind = "ol" if ordered else "ul" if bullet else None
        if in_list and kind != in_list:
            out.append(f"</{in_list}>")
            in_list = None
        if kind:
            if not in_list:
                out.append(f"<{kind}>")
                in_list = kind
            out.append(f"<li>{inline((ordered or bullet).group(1))}</li>")
        elif line.startswith("#"):
            level = min(len(line) - len(line.lstrip("#")), 3)
            out.append(f"<h{level}>{inline(line.lstrip('#').strip())}</h{level}>")
        elif line.strip():
            out.append(f"<p>{inline(line)}</p>")
    if in_list:
        out.append(f"</{in_list}>")
    if in_code:
        out.append("</code></pre>")
    out.append("</body></html>")
    return "\n".join(out)


def main():
    source, target = sys.argv[1], sys.argv[2]
    with open(source, encoding="utf-8") as handle:
        page = convert(handle.read())
    with tempfile.NamedTemporaryFile("w", suffix=".html", encoding="utf-8", delete=False) as handle:
        handle.write(page)
        path = handle.name
    subprocess.run(["textutil", "-convert", "rtf", "-output", target, path], check=True)


if __name__ == "__main__":
    main()

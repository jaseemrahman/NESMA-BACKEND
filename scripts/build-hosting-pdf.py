#!/usr/bin/env python3
"""Render deploy/HOSTING.md as docs/NIT_Hosting_Guide.pdf (NIT colours, DejaVu fonts).

    venv/bin/python scripts/build-hosting-pdf.py

Supports the Markdown used in HOSTING.md: # / ## headings, paragraphs, > notes,
- bullets, 1. numbered items, | tables |, ``` code blocks ```, `code` and **bold**.
"""
import html
import re
from pathlib import Path

from reportlab.lib import colors
from reportlab.lib.enums import TA_LEFT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (KeepTogether, Paragraph, Preformatted, SimpleDocTemplate, Spacer, Table,
                                TableStyle)

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / 'deploy' / 'HOSTING.md'
OUT = ROOT / 'docs' / 'NIT_Hosting_Guide.pdf'
ASSETS = ROOT / 'superadmin' / 'pdf_assets'

NAVY = colors.HexColor('#2E368F')
CYAN = colors.HexColor('#81D1E8')
INK = colors.HexColor('#1F2433')
MUTED = colors.HexColor('#5B6275')
LINE = colors.HexColor('#D9DDEA')
ZEBRA = colors.HexColor('#F5F7FC')
CODE_BG = colors.HexColor('#F1F3F9')

pdfmetrics.registerFont(TTFont('DejaVu', str(ASSETS / 'DejaVuSans.ttf')))
pdfmetrics.registerFont(TTFont('DejaVu-Bold', str(ASSETS / 'DejaVuSans-Bold.ttf')))
pdfmetrics.registerFontFamily('DejaVu', normal='DejaVu', bold='DejaVu-Bold', italic='DejaVu', boldItalic='DejaVu-Bold')
MONO = 'DejaVu'
for path, idx in (('/System/Library/Fonts/Menlo.ttc', 0), ('/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf', None)):
    try:
        pdfmetrics.registerFont(TTFont('Mono', path, subfontIndex=idx) if idx is not None else TTFont('Mono', path))
        MONO = 'Mono'
        break
    except Exception:
        continue

body = ParagraphStyle('body', fontName='DejaVu', fontSize=9.2, leading=13.2, textColor=INK, alignment=TA_LEFT, spaceAfter=5)
small = ParagraphStyle('small', parent=body, fontSize=8.2, leading=11, spaceAfter=0)
cell = ParagraphStyle('cell', parent=small)
cell_head = ParagraphStyle('cellh', parent=small, fontName='DejaVu-Bold', textColor=colors.white)
h2 = ParagraphStyle('h2', fontName='DejaVu-Bold', fontSize=13, leading=17, textColor=NAVY, spaceBefore=12, spaceAfter=6)
note = ParagraphStyle('note', parent=body, textColor=NAVY, backColor=colors.HexColor('#EAF7FB'), borderPadding=(5, 7, 5, 7),
                      borderColor=CYAN, borderWidth=0, leftIndent=2, spaceBefore=4, spaceAfter=9)
bullet = ParagraphStyle('bullet', parent=body, leftIndent=12, bulletIndent=2, spaceAfter=3)
code_style = ParagraphStyle('code', fontName=MONO, fontSize=7.6, leading=10.4, textColor=INK, backColor=CODE_BG,
                            borderPadding=(6, 6, 6, 6), leftIndent=4, rightIndent=4, spaceBefore=4, spaceAfter=10)


def inline(text):
    """Markdown inline -> reportlab mini-HTML."""
    out, parts = [], re.split(r'(`[^`]*`)', text)
    for part in parts:
        if part.startswith('`') and part.endswith('`') and len(part) >= 2:
            code = html.escape(part[1:-1]).replace('\\|', '|')
            out.append(f'<font name="{MONO}" color="#2E368F">{code}</font>')
        else:
            t = html.escape(part).replace('\\|', '|')
            t = re.sub(r'\*\*(.+?)\*\*', r'<b>\1</b>', t)
            out.append(t)
    return ''.join(out)


def split_row(line):
    line = line.strip().strip('|')
    cells, cur, in_code, i = [], '', False, 0
    while i < len(line):
        ch = line[i]
        if ch == '\\' and i + 1 < len(line) and line[i + 1] == '|':
            cur += '\\|'; i += 2; continue
        if ch == '`':
            in_code = not in_code
        if ch == '|' and not in_code:
            cells.append(cur.strip()); cur = ''
        else:
            cur += ch
        i += 1
    cells.append(cur.strip())
    return cells


def make_table(rows, width):
    header, data = rows[0], rows[2:]
    n = len(header)
    # column widths: first column narrower when it holds labels
    lens = [max(len(r[c]) if c < len(r) else 0 for r in [header] + data) for c in range(n)]
    total = sum(min(l, 70) for l in lens) or 1
    widths = [max(width * min(l, 70) / total, 28 * mm) for l in lens]
    scale = width / sum(widths)
    widths = [w * scale for w in widths]
    table_data = [[Paragraph(inline(h), cell_head) for h in header]]
    for r in data:
        r = (r + [''] * n)[:n]
        table_data.append([Paragraph(inline(c), cell) for c in r])
    t = Table(table_data, colWidths=widths, repeatRows=1, hAlign='LEFT')
    style = [
        ('BACKGROUND', (0, 0), (-1, 0), NAVY),
        ('VALIGN', (0, 0), (-1, -1), 'TOP'),
        ('LINEBELOW', (0, 0), (-1, -1), 0.4, LINE),
        ('BOX', (0, 0), (-1, -1), 0.4, LINE),
        ('TOPPADDING', (0, 0), (-1, -1), 4), ('BOTTOMPADDING', (0, 0), (-1, -1), 4),
        ('LEFTPADDING', (0, 0), (-1, -1), 5), ('RIGHTPADDING', (0, 0), (-1, -1), 5),
    ]
    for i in range(1, len(table_data)):
        if i % 2 == 0:
            style.append(('BACKGROUND', (0, i), (-1, i), ZEBRA))
    t.setStyle(TableStyle(style))
    return t


def build():
    lines = SRC.read_text(encoding='utf-8').splitlines()
    title = lines[0].lstrip('# ').strip()
    subtitle = ''
    i = 1
    while i < len(lines) and not lines[i].strip():
        i += 1
    if i < len(lines) and not lines[i].startswith(('#', '>', '|', '-', '`')):
        subtitle = lines[i].strip(); i += 1
        parts = [x.strip() for x in subtitle.split('·')]
        if len(parts) > 1 and 'Technology' in parts[0]:
            subtitle = ' · '.join(parts[1:])

    doc = SimpleDocTemplate(str(OUT), pagesize=A4, leftMargin=16 * mm, rightMargin=16 * mm,
                            topMargin=34 * mm, bottomMargin=16 * mm, title=title,
                            author='NIT', subject='Hosting guide')
    width = doc.width
    story, para, pending = [], [], []

    class Story(list):
        def append(self, item):
            if pending and not isinstance(item, Spacer):
                item = KeepTogether([pending.pop(), item])
            super().append(item)
    story = Story()

    def flush():
        if para:
            story.append(Paragraph(inline(' '.join(para)), body)); para.clear()

    while i < len(lines):
        line = lines[i]
        s = line.strip()
        if s.startswith('```'):
            flush(); i += 1; buf = []
            while i < len(lines) and not lines[i].strip().startswith('```'):
                buf.append(lines[i]); i += 1
            story.append(KeepTogether([Preformatted('\n'.join(buf), code_style)])); i += 1; continue
        if s.startswith('## '):
            flush()
            pending.append(Paragraph(inline(s[3:]), h2)); i += 1; continue
        if s.startswith('|'):
            flush(); rows = []
            while i < len(lines) and lines[i].strip().startswith('|'):
                rows.append(split_row(lines[i])); i += 1
            story.append(make_table(rows, width)); story.append(Spacer(1, 7)); continue
        if s.startswith('> '):
            flush(); story.append(Paragraph(inline(s[2:]), note)); i += 1; continue
        m = re.match(r'^(\s*)(- |\d+\. )(.*)', line)
        if m:
            flush()
            text, marker = m.group(3), m.group(2).strip()
            i += 1
            while i < len(lines) and lines[i].startswith('  ') and lines[i].strip() and not re.match(r'^\s*(- |\d+\. )', lines[i]):
                text += ' ' + lines[i].strip(); i += 1
            story.append(Paragraph(inline(text), bullet, bulletText='•' if marker == '-' else marker)); continue
        if not s:
            flush(); i += 1; continue
        para.append(s); i += 1
    flush()

    logo = ASSETS / 'nit-logo.png'

    def decorate(canvas, d):
        canvas.saveState()
        w, h = A4
        canvas.setFillColor(NAVY); canvas.rect(0, h - 24 * mm, w, 24 * mm, stroke=0, fill=1)
        canvas.setFillColor(CYAN); canvas.rect(0, h - 25.2 * mm, w, 1.2 * mm, stroke=0, fill=1)
        # logo on a white chip so its colours stay correct on navy
        canvas.setFillColor(colors.white)
        canvas.roundRect(16 * mm, h - 19.5 * mm, 47 * mm, 15 * mm, 2 * mm, stroke=0, fill=1)
        canvas.drawImage(str(logo), 18 * mm, h - 17.6 * mm, width=43 * mm, height=43 * mm * 157 / 838, mask='auto')
        canvas.setFillColor(colors.white)
        canvas.setFont('DejaVu-Bold', 13); canvas.drawRightString(w - 16 * mm, h - 11 * mm, title)
        canvas.setFont('DejaVu', 7.6); canvas.drawRightString(w - 16 * mm, h - 16.5 * mm, subtitle)
        canvas.setFillColor(MUTED); canvas.setFont('DejaVu', 7.5)
        canvas.drawString(16 * mm, 9 * mm, 'Confidential - for NIT administrators. Contains no passwords.')
        canvas.drawRightString(w - 16 * mm, 9 * mm, f'Page {d.page}')
        canvas.setStrokeColor(LINE); canvas.setLineWidth(0.5); canvas.line(16 * mm, 12.5 * mm, w - 16 * mm, 12.5 * mm)
        canvas.restoreState()

    doc.build(story, onFirstPage=decorate, onLaterPages=decorate)
    print(f'wrote {OUT.relative_to(ROOT)}')


if __name__ == '__main__':
    build()

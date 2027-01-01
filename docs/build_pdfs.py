#!/usr/bin/env python3
# Copyright 2026 NolanHo
# SPDX-License-Identifier: Apache-2.0
"""
Builds publication-grade English and Chinese PDF Technical Reports from
`docs/TECHNICAL_REPORT.md` and `docs/TECHNICAL_REPORT.zh-CN.md` using
headless Google Chrome with:
  - Editorial Washi & Vermilion paged-media CSS (@page running headers + page numbers)
  - Crisp vector inline SVGs (Fig 1-6 + bespoke localized Architecture SVG)
  - Native Chromium MathML rendering for all display & inline LaTeX equations
"""

import html
import re
import subprocess
import tempfile
from pathlib import Path

from markdown_it import MarkdownIt

ROOT = Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
FIG_DIR = DOCS / "figures"

CHROME_BIN = "/usr/bin/google-chrome"


def render_architecture_svg(lang: str) -> str:
    """Publication-grade vector architecture diagram replacing the Mermaid block in PDFs."""
    if lang == "zh":
        t_host = "Linux 主机 (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"
        t_wire = "5 GHz Wi-Fi 6 · QUIC v1"
        t_client = "macOS 客户端 (Apple M5 + 120 Hz Liquid Retina XDR)"
        n_app = ("Linux / Wine / Steam", "云应用沙箱 (0% 待机 GPU)")
        n_comp = ("内嵌 wlroots-0.20 合成器", "多平面 DCC DMA-BUF + 图集")
        n_enc = ("直连 libva + libavcodec", "HEVC / AV1 SCC · 32-ROI")
        n_cls = ("语义分类 + 滚动 ST-444", "64x64 · QOI-CbCr · 静态跳帧")
        n_sched = ("跨层 QUIC 调度器", "mini-GCC + Gilbert-Elliott RS-FEC")
        n_ctrl = ("0x01/0x02 控制与输入面", "Priority-100 · 光标形态 / 剪贴板 / 窗口")
        n_rx = ("Swift StreamCore", "零第三方依赖 · QUIC + RS-FEC 解码")
        n_vt = ("VideoToolbox 硬解", "HEVC / AV1 (1.56 ms)")
        n_st = ("St444Decoder + 显存平移", "MTLBlitCommandEncoder")
        n_mtl = ("单 Pass Metal 4:4:4 融合", "BT.709 + UV 裁剪 (< 0.05 ms)")
        n_win = ("原生 NSWindow 多窗口", "1:1 Retina + 0 ms 光标")
        n_pll = ("CVDisplayLink 120 Hz VSync PLL", "2.0 ms 相位锁定 + 突发丢包反馈")
        lbl_dma = "DRM_PRIME_2"
        lbl_wire_m = "0x10 / 0x20 FEC"
        lbl_wire_c = "0x01/0x02 可靠流"
    else:
        t_host = "Linux Host (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"
        t_wire = "5 GHz Wi-Fi 6 · QUIC v1"
        t_client = "macOS Client (Apple M5 + 120 Hz Liquid Retina XDR)"
        n_app = ("Linux / Wine / Steam", "Headless Sandbox (0% GPU)")
        n_comp = ("Embedded wlroots-0.20", "DCC DMA-BUF + Atlas")
        n_enc = ("Direct libva + libavcodec", "HEVC / AV1 SCC · 32-ROI")
        n_cls = ("Classifier + Scroll ST-444", "64x64 · QOI-CbCr · Idle Skip")
        n_sched = ("Cross-Layer QUIC Scheduler", "mini-GCC + Gilbert-Elliott RS-FEC")
        n_ctrl = ("0x01/0x02 Control & Input", "Priority-100 · Cursor / Clipboard / WM")
        n_rx = ("Swift StreamCore", "Zero-Dep QUIC + RS-FEC Decoder")
        n_vt = ("VideoToolbox HW Decode", "HEVC / AV1 (1.56 ms)")
        n_st = ("St444Decoder + GPU Shift", "MTLBlitCommandEncoder")
        n_mtl = ("Metal BT.709 4:4:4 Fusion", "Single-Pass + UV (< 0.05 ms)")
        n_win = ("Native NSWindow / Rootless", "1:1 Retina + 0 ms Cursor")
        n_pll = ("CVDisplayLink 120 Hz VSync PLL", "2.0 ms Phase Lock + Burst Telemetry")
        lbl_dma = "DRM_PRIME_2"
        lbl_wire_m = "0x10 / 0x20 FEC"
        lbl_wire_c = "0x01/0x02 Pri-100"

    def box(x, y, w, h, title, sub, fill="#FFFFFF", stroke="#CBD5E1", accent=None):
        s = [f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="6" fill="{fill}" stroke="{stroke}" stroke-width="1.2"/>']
        if accent:
            s.append(f'<rect x="{x}" y="{y}" width="4" height="{h}" rx="2" fill="{accent}"/>')
        tx = x + (11 if accent else 8)
        s.append(f'<text x="{tx}" y="{y+16}" class="bt">{html.escape(title)}</text>')
        s.append(f'<text x="{tx}" y="{y+29}" class="bs">{html.escape(sub)}</text>')
        return "\n  ".join(s)

    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 760 284" width="760" height="284">
  <defs>
    <marker id="arr" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1 L 10 5 L 0 9 z" fill="#475569"/>
    </marker>
    <marker id="arrR" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1 L 10 5 L 0 9 z" fill="#C84B31"/>
    </marker>
  </defs>
  <style>
    .hdr {{ font: 700 10px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #111827; }}
    .whdr {{ font: 700 8.5px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #1F6F54; }}
    .bt {{ font: 600 8.7px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #111827; }}
    .bs {{ font: 400 7.4px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #64748B; }}
    .lbl {{ font: 600 7.4px "Noto Sans Mono", monospace; fill: #475569; }}
  </style>
  <rect width="760" height="284" rx="8" fill="#FFFFFF"/>

  <!-- Host Zone -->
  <rect x="10" y="10" width="330" height="264" rx="8" fill="#FAF9F6" stroke="#E2E8F0" stroke-width="1.2"/>
  <text x="20" y="27" class="hdr">{html.escape(t_host)}</text>
  {box(20, 36, 148, 38, n_app[0], n_app[1], stroke="#CBD5E1")}
  {box(182, 36, 148, 38, n_comp[0], n_comp[1], stroke="#C84B31", accent="#C84B31")}
  {box(20, 96, 148, 38, n_enc[0], n_enc[1], stroke="#C84B31", accent="#C84B31")}
  {box(182, 96, 148, 38, n_cls[0], n_cls[1], stroke="#1F6F54", accent="#1F6F54")}
  {box(20, 158, 310, 38, n_sched[0], n_sched[1], fill="#FFF7F5", stroke="#C84B31", accent="#C84B31")}
  {box(20, 220, 310, 38, n_ctrl[0], n_ctrl[1], fill="#F0FDF4", stroke="#1F6F54", accent="#1F6F54")}

  <!-- Wire Divider -->
  <rect x="350" y="10" width="60" height="264" rx="8" fill="#F0FDF4" stroke="#BBF7D0" stroke-dasharray="4,3"/>
  <text x="380" y="142" transform="rotate(-90 380 142)" text-anchor="middle" class="whdr">{html.escape(t_wire)}</text>

  <!-- Client Zone -->
  <rect x="420" y="10" width="330" height="264" rx="8" fill="#F8FAFC" stroke="#E2E8F0" stroke-width="1.2"/>
  <text x="430" y="27" class="hdr">{html.escape(t_client)}</text>
  {box(430, 36, 310, 38, n_rx[0], n_rx[1], stroke="#1F6F54", accent="#1F6F54")}
  {box(430, 96, 148, 38, n_vt[0], n_vt[1], stroke="#CBD5E1")}
  {box(592, 96, 148, 38, n_st[0], n_st[1], stroke="#C84B31", accent="#C84B31")}
  {box(430, 158, 148, 38, n_mtl[0], n_mtl[1], fill="#FFF7F5", stroke="#C84B31", accent="#C84B31")}
  {box(592, 158, 148, 38, n_win[0], n_win[1], stroke="#1F6F54", accent="#1F6F54")}
  {box(430, 220, 310, 38, n_pll[0], n_pll[1], fill="#EFF6FF", stroke="#60A5FA", accent="#3B82F6")}

  <!-- Host Arrows -->
  <line x1="168" y1="55" x2="180" y2="55" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <path d="M 225 74 L 225 84 L 94 84 L 94 94" fill="none" stroke="#C84B31" stroke-width="1.3" marker-end="url(#arrR)"/>
  <text x="148" y="81" text-anchor="middle" class="lbl" style="fill:#C84B31">{lbl_dma}</text>
  <line x1="256" y1="74" x2="256" y2="94" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <line x1="94" y1="134" x2="94" y2="156" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <line x1="256" y1="134" x2="256" y2="156" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>

  <!-- Cross-Wire Arrows -->
  <path d="M 330 177 L 344 177 L 344 55 L 428 55" fill="none" stroke="#C84B31" stroke-width="1.5" marker-end="url(#arrR)"/>
  <text x="380" y="48" text-anchor="middle" class="lbl" style="fill:#C84B31">{lbl_wire_m}</text>
  <line x1="330" y1="234" x2="428" y2="234" stroke="#1F6F54" stroke-width="1.3" marker-end="url(#arr)"/>
  <text x="380" y="229" text-anchor="middle" class="lbl" style="fill:#1F6F54">{lbl_wire_c}</text>
  <path d="M 430 248 L 336 248 L 336 196" fill="none" stroke="#3B82F6" stroke-width="1.3" stroke-dasharray="3,2" marker-end="url(#arr)"/>

  <!-- Client Arrows -->
  <path d="M 540 74 L 540 84 L 504 84 L 504 94" fill="none" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <path d="M 630 74 L 630 84 L 666 84 L 666 94" fill="none" stroke="#C84B31" stroke-width="1.3" marker-end="url(#arrR)"/>
  <line x1="504" y1="134" x2="504" y2="156" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <path d="M 666 134 L 666 146 L 540 146 L 540 156" fill="none" stroke="#C84B31" stroke-width="1.3" marker-end="url(#arrR)"/>
  <line x1="578" y1="177" x2="590" y2="177" stroke="#475569" stroke-width="1.3" marker-end="url(#arr)"/>
  <line x1="666" y1="196" x2="666" y2="218" stroke="#3B82F6" stroke-width="1.3" marker-end="url(#arr)"/>
</svg>'''


# Handcrafted publication-grade native MathML for the 3 display equations in the report
MATHML_BT709 = '''<div class="math-block"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
  <mtable columnalign="right left" rowspacing="0.6em" columnspacing="0.3em">
    <mtr>
      <mtd><mi>Y</mi></mtd>
      <mtd><mo>=</mo><mn>0.2126</mn><msub><mi>R</mi><mn>420</mn></msub><mo>+</mo><mn>0.7152</mn><msub><mi>G</mi><mn>420</mn></msub><mo>+</mo><mn>0.0722</mn><msub><mi>B</mi><mn>420</mn></msub></mtd>
    </mtr>
    <mtr>
      <mtd><mrow><mo>[</mo><mtable><mtr><mtd><msub><mi>R</mi><mn>444</mn></msub></mtd></mtr><mtr><mtd><msub><mi>G</mi><mn>444</mn></msub></mtd></mtr><mtr><mtd><msub><mi>B</mi><mn>444</mn></msub></mtd></mtr></mtable><mo>]</mo></mrow></mtd>
      <mtd><mo>=</mo><msub><mi>clamp</mi><mrow><mo>[</mo><mn>0</mn><mo>,</mo><mn>1</mn><mo>]</mo></mrow></msub><mspace width="0.15em"/><mrow><mo>(</mo><mrow><mo>[</mo><mtable><mtr><mtd><mi>Y</mi></mtd></mtr><mtr><mtd><mi>Y</mi></mtd></mtr><mtr><mtd><mi>Y</mi></mtd></mtr></mtable><mo>]</mo></mrow><mo>+</mo><mrow><mo>[</mo><mtable><mtr><mtd><mn>0</mn></mtd><mtd><mn>1.5748</mn></mtd></mtr><mtr><mtd><mo>−</mo><mn>0.187324</mn></mtd><mtd><mo>−</mo><mn>0.468124</mn></mtd></mtr><mtr><mtd><mn>1.8556</mn></mtd><mtd><mn>0</mn></mtd></mtr></mtable><mo>]</mo></mrow><mrow><mo>[</mo><mtable><mtr><mtd><msub><mi>C</mi><mi>b</mi></msub><mo>−</mo><mn>0.5</mn></mtd></mtr><mtr><mtd><msub><mi>C</mi><mi>r</mi></msub><mo>−</mo><mn>0.5</mn></mtd></mtr></mtable><mo>]</mo></mrow><mo>)</mo></mrow></mtd>
    </mtr>
  </mtable>
</math></div>'''

MATHML_FEC_M = '''<div class="math-block"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
  <msup><mi>m</mi><mo>*</mo></msup><mo>=</mo>
  <mo>⌈</mo>
  <mi>k</mi><msub><mi>π</mi><mi>B</mi></msub>
  <mo>+</mo>
  <msub><mi>z</mi><mtext>tier</mtext></msub>
  <msqrt><mrow><mi>k</mi><msub><mi>π</mi><mi>B</mi></msub><mo>(</mo><mn>1</mn><mo>−</mo><msub><mi>π</mi><mi>B</mi></msub><mo>)</mo><mo>(</mo><mn>2</mn><msub><mi>L</mi><mi>b</mi></msub><mo>−</mo><mn>1</mn><mo>)</mo></mrow></msqrt>
  <mo>+</mo>
  <mn>0.5</mn><msub><mi>L</mi><mi>b</mi></msub>
  <mo>⌉</mo>
</math></div>'''

MATHML_RATE_SPLIT = '''<div class="math-block"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
  <msub><mi>R</mi><mi>v</mi></msub><mo>=</mo>
  <mo>⌊</mo><mfrac><msub><mi>B</mi><mtext>gcc</mtext></msub><mrow><mn>1</mn><mo>+</mo><msup><mi>m</mi><mo>*</mo></msup><mo>/</mo><mi>k</mi></mrow></mfrac><mo>⌋</mo>
  <mo>,</mo><mspace width="2em"/>
  <msub><mi>R</mi><mi>f</mi></msub><mo>=</mo><msub><mi>B</mi><mtext>gcc</mtext></msub><mo>−</mo><msub><mi>R</mi><mi>v</mi></msub>
</math></div>'''


INLINE_MATH_MAP = {
    r"\Delta\text{QP} \approx -14": "ΔQP ≈ −14",
    r"R_v + R_f \le B_{\text{gcc}}": "<i>R</i><sub>v</sub> + <i>R</i><sub>f</sub> ≤ <i>B</i><sub>gcc</sub>",
    r"\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}": "MSE Ratio = 10<sup>ΔPSNR / 10</sup>",
    r"L_b=3": "<i>L</i><sub>b</sub> = 3",
    r"L_b=1.2": "<i>L</i><sub>b</sub> = 1.2",
    r"L_b=3.0": "<i>L</i><sub>b</sub> = 3.0",
    r"L_b=4.0": "<i>L</i><sub>b</sub> = 4.0",
    r"L_b": "<i>L</i><sub>b</sub>",
    r"O(\text{dirty area})": "<i>O</i>(dirty area)",
    r"|\Delta Y| \ge 28": "|Δ<i>Y</i>| ≥ 28",
    r"|\Delta(R-G)| \ge 22": "|Δ(<i>R</i> − <i>G</i>)| ≥ 22",
    r"|\Delta(B-G)| \ge 22": "|Δ(<i>B</i> − <i>G</i>)| ≥ 22",
    r"\Delta \in [-4, +3]": "Δ ∈ [−4, +3]",
    r"Y": "<i>Y</i>",
    r"N": "<i>N</i>",
    r"O(1)": "<i>O</i>(1)",
    r"r = 1/L_b": "<i>r</i> = 1 / <i>L</i><sub>b</sub>",
    r"p = \frac{\pi_B r}{1 - \pi_B}": "<i>p</i> = π<sub>B</sub><i>r</i> / (1 − π<sub>B</sub>)",
    r"(2 L_b - 1)": "(2<i>L</i><sub>b</sub> − 1)",
    r"m^*": "<i>m</i><sup>*</sup>",
    r"k": "<i>k</i>",
    r"z_{\text{tier}} = 3.2": "<i>z</i><sub>tier</sub> = 3.2",
    r"z_{\text{tier}} = 2.6": "<i>z</i><sub>tier</sub> = 2.6",
    r"B_{\text{gcc}}": "<i>B</i><sub>gcc</sub>",
    r"\pi_B < 0.3\%": "π<sub>B</sub> &lt; 0.3%",
    r"m^* = 0": "<i>m</i><sup>*</sup> = 0",
    r"\Delta \phi = t_{\text{vsync}} - t_{\text{arrival}}": "Δφ = <i>t</i><sub>vsync</sub> − <i>t</i><sub>arrival</sub>",
    r"\pm 1.5\text{ ms}": "±1.5 ms",
    r"\Delta \phi^* = 2.0\text{ ms}": "Δφ<sup>*</sup> = 2.0 ms",
    r"\text{MSE}^{-1}": "MSE<sup>−1</sup>",
    r"\text{PSNR} = 10 \log_{10}(255^2 / \text{MSE})": "PSNR = 10 log<sub>10</sub>(255<sup>2</sup> / MSE)",
}


def replace_math(md_text: str) -> str:
    """Replaces display $$...$$ blocks with exact MathML and inline $...$ with crisp HTML math."""
    def repl_display(m):
        body = m.group(1)
        if "0.2126" in body:
            return "\n" + MATHML_BT709 + "\n"
        if "z_{\\text{tier}}" in body:
            return "\n" + MATHML_FEC_M + "\n"
        if "B_{\\text{gcc}}" in body:
            return "\n" + MATHML_RATE_SPLIT + "\n"
        return f"\n<div class='math-block'><code>{html.escape(body.strip())}</code></div>\n"

    text = re.sub(r"\$\$(.*?)\$\$", repl_display, md_text, flags=re.S)

    # Protect fenced code blocks from inline $ replacement
    code_blocks = []
    def stash_code(m):
        code_blocks.append(m.group(0))
        return f"@@CODEBLOCK_{len(code_blocks)-1}@@"

    text = re.sub(r"```.*?```", stash_code, text, flags=re.S)

    def repl_inline(m):
        expr = m.group(1).strip()
        if expr in INLINE_MATH_MAP:
            return f'<span class="math-inline">{INLINE_MATH_MAP[expr]}</span>'
        raise ValueError(f"Unmapped inline math expression: ${expr}$")

    text = re.sub(r"\$([^$\n]+?)\$", repl_inline, text)

    for i, cb in enumerate(code_blocks):
        text = text.replace(f"@@CODEBLOCK_{i}@@", cb)
    return text


def preprocess_markdown(md_text: str, lang: str) -> tuple[str, str, list[str]]:
    """Extracts title + metadata header for editorial cover block, replaces Mermaid & math."""
    lines = md_text.splitlines()
    title = lines[0].lstrip("# ").strip()
    meta_lines = []
    body_start = 1
    for i in range(1, min(15, len(lines))):
        line = lines[i].strip()
        if line == "---":
            body_start = i + 1
            break
        if line:
            meta_lines.append(line.rstrip("  "))

    body_md = "\n".join(lines[body_start:])
    body_md = replace_math(body_md)

    # Replace mermaid block with bespoke vector SVG placeholder
    arch_cap = (
        "图 0：Kagami 1.0 端到端系统架构（内嵌 wlroots-0.20 零拷贝 DMA-BUF + ST-444 + 跨层 QUIC + Metal 融合）"
        if lang == "zh"
        else "Fig 0. Kagami 1.0 End-to-End Architecture (Embedded wlroots-0.20 Zero-Copy DMA-BUF + ST-444 + Cross-Layer QUIC + Metal Fusion)"
    )
    arch_html = f'<figure class="fig">{render_architecture_svg(lang)}<figcaption>{html.escape(arch_cap)}</figcaption></figure>'
    body_md = re.sub(r"```mermaid.*?```", lambda _: "\n" + arch_html + "\n", body_md, flags=re.S)

    return title, body_md, meta_lines


def inline_svg_images(html_str: str) -> str:
    """Replaces <p><img src="figures/xxx.svg" alt="..."></p> with crisp inline vector <figure>."""
    def repl_img(m):
        alt = html.unescape(m.group(1))
        src = m.group(2)
        svg_path = DOCS / src
        if svg_path.exists() and svg_path.suffix == ".svg":
            svg_raw = svg_path.read_text(encoding="utf-8")
            # Strip XML prolog if present
            svg_raw = re.sub(r"<\?xml.*?\?>", "", svg_raw).strip()
            return f'<figure class="fig">{svg_raw}<figcaption>{html.escape(alt)}</figcaption></figure>'
        return m.group(0)

    return re.sub(
        r'<p><img\s+src="([^"]+)"\s+alt="([^"]*)"\s*/?></p>',
        lambda m: repl_img(re.match(r"(.*)\|\|\|(.*)", f"{m.group(2)}|||{m.group(1)}")),
        html_str,
    )


def build_html(md_path: Path, lang: str) -> str:
    md_text = md_path.read_text(encoding="utf-8")
    title, body_md, meta_lines = preprocess_markdown(md_text, lang)

    md = MarkdownIt("commonmark", {"html": True, "typographer": False}).enable("table")
    body_html = md.render(body_md)
    body_html = inline_svg_images(body_html)

    # Convert relative repo links to clickable GitHub HTTPS links inside the standalone PDF
    body_html = re.sub(
        r'href="\.\./([^"]+)"',
        r'href="https://github.com/NolanHo/kagami/blob/main/\1"',
        body_html,
    )
    # Highlight Kagami rows inside tables cleanly
    body_html = re.sub(
        r"<tr>\s*(<td[^>]*>(?:[^<]*<strong>[^<]*Kagami|[^<]*Kagami 1\.0))",
        r'<tr class="kagami-row">\1',
        body_html,
    )

    meta_html = "\n".join(
        f"<div class='meta-line'>{md.renderInline(m)}</div>" for m in meta_lines
    )

    if lang == "zh":
        body_font = '"Noto Serif CJK SC", "Noto Serif", serif'
        ui_font = '"Noto Sans CJK SC", "Noto Sans", sans-serif'
        mono_font = '"Noto Sans Mono", "Noto Sans Mono CJK SC", monospace'
        hdr_left = "Kagami (鏡) 技术报告"
        ftr_page = '"第 " counter(page) " / " counter(pages) " 页"'
        badge = "TECHNICAL REPORT · 中文版"
        lh = "1.62"
    else:
        body_font = '"Noto Serif", "Liberation Serif", Georgia, serif'
        ui_font = '"Noto Sans", "Liberation Sans", sans-serif'
        mono_font = '"Noto Sans Mono", "DejaVu Sans Mono", monospace'
        hdr_left = "Kagami (鏡) Technical Report"
        ftr_page = '"Page " counter(page) " / " counter(pages)'
        badge = "TECHNICAL REPORT · ENGLISH EDITION"
        lh = "1.50"

    return f'''<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8"/>
<title>{html.escape(title)}</title>
<style>
  @page {{
    size: A4;
    margin: 16.5mm 14.5mm 16.5mm 14.5mm;
    @top-left {{
      content: "{hdr_left}";
      font: 500 7.5pt {ui_font};
      color: #6B7280;
      border-bottom: 0.5pt solid #E5E7EB;
      padding-bottom: 4pt;
      margin-bottom: 6pt;
    }}
    @top-right {{
      content: "NolanHo/kagami · Apache-2.0";
      font: 400 7.5pt {mono_font};
      color: #6B7280;
      border-bottom: 0.5pt solid #E5E7EB;
      padding-bottom: 4pt;
      margin-bottom: 6pt;
    }}
    @bottom-left {{
      content: "https://github.com/NolanHo/kagami";
      font: 400 7.5pt {mono_font};
      color: #9CA3AF;
    }}
    @bottom-right {{
      content: {ftr_page};
      font: 500 7.5pt {ui_font};
      color: #6B7280;
    }}
  }}
  @page :first {{
    margin-top: 14mm;
    @top-left {{ content: none; border: none; }}
    @top-right {{ content: none; border: none; }}
  }}

  * {{ box-sizing: border-box; }}
  body {{
    font-family: {body_font};
    font-size: 9.2pt;
    line-height: {lh};
    color: #1F2937;
    margin: 0;
    padding: 0;
  }}

  /* Editorial Masthead Cover Header */
  .masthead {{
    border-top: 3.5pt solid #C84B31;
    border-bottom: 1pt solid #E5E7EB;
    padding: 12pt 0 10pt 0;
    margin-bottom: 14pt;
  }}
  .badge {{
    font-family: {ui_font};
    font-size: 7.5pt;
    font-weight: 700;
    letter-spacing: 0.12em;
    color: #C84B31;
    margin-bottom: 5pt;
  }}
  .masthead h1 {{
    font-family: {ui_font};
    font-size: 17.5pt;
    line-height: 1.25;
    font-weight: 700;
    color: #111827;
    margin: 0 0 9pt 0;
  }}
  .meta-box {{
    background: #FAF9F6;
    border-left: 2.5pt solid #1F6F54;
    padding: 6.5pt 10pt;
    border-radius: 0 4pt 4pt 0;
    font-family: {ui_font};
    font-size: 8.2pt;
    line-height: 1.48;
    color: #374151;
  }}
  .meta-line {{ margin: 1.5pt 0; }}
  .meta-line code {{
    font-family: {mono_font};
    font-size: 7.8pt;
    background: #EEF2F6;
    padding: 0.5pt 3pt;
    border-radius: 2pt;
  }}

  h2 {{
    font-family: {ui_font};
    font-size: 12.2pt;
    font-weight: 700;
    color: #111827;
    border-bottom: 1pt solid #E5E7EB;
    padding-bottom: 3pt;
    margin: 15pt 0 7pt 0;
    break-after: avoid;
    page-break-after: avoid;
  }}
  h3 {{
    font-family: {ui_font};
    font-size: 10.2pt;
    font-weight: 700;
    color: #C84B31;
    margin: 11pt 0 4.5pt 0;
    break-after: avoid;
    page-break-after: avoid;
  }}
  p {{
    margin: 0 0 6pt 0;
    text-align: justify;
    orphans: 3;
    widows: 3;
  }}
  p:has(> strong:only-child) {{
    break-after: avoid;
    page-break-after: avoid;
    margin-top: 6pt;
    margin-bottom: 3pt;
  }}
  ul, ol {{
    margin: 3pt 0 7.5pt 0;
    padding-left: 16pt;
  }}
  li {{
    margin-bottom: 3.5pt;
    text-align: justify;
  }}
  hr {{
    border: none;
    border-top: 0.6pt solid #E5E7EB;
    margin: 11pt 0;
  }}
  a {{
    color: #1F6F54;
    text-decoration: none;
  }}
  code {{
    font-family: {mono_font};
    font-size: 7.8pt;
    background: #F3F4F6;
    color: #111827;
    padding: 0.5pt 2.8pt;
    border-radius: 2.5pt;
  }}
  pre {{
    background: #F8FAFC;
    border: 0.6pt solid #E2E8F0;
    border-left: 2.5pt solid #475569;
    border-radius: 4pt;
    padding: 7pt 9pt;
    margin: 7pt 0 9pt 0;
    overflow: hidden;
    break-inside: avoid;
    page-break-inside: avoid;
  }}
  pre code {{
    background: transparent;
    padding: 0;
    font-size: 6.7pt;
    line-height: 1.40;
    white-space: pre-wrap;
    word-break: break-word;
  }}
  blockquote {{
    background: #FFFBF5;
    border-left: 2.5pt solid #C84B31;
    margin: 7pt 0 9pt 0;
    padding: 6pt 10pt;
    border-radius: 0 4pt 4pt 0;
    font-size: 8.5pt;
    color: #374151;
    break-inside: avoid;
  }}
  blockquote p:last-child {{ margin-bottom: 0; }}

  /* Publication Tables */
  table {{
    width: 100%;
    border-collapse: collapse;
    margin: 7pt 0 10pt 0;
    font-family: {ui_font};
    font-size: 7.4pt;
    line-height: 1.34;
    table-layout: auto;
  }}
  thead {{ display: table-header-group; }}
  tr {{ break-inside: avoid; page-break-inside: avoid; }}
  th {{
    background: #F3F4F6;
    color: #111827;
    font-weight: 700;
    text-align: left;
    padding: 4.5pt 5pt;
    border-top: 1.2pt solid #374151;
    border-bottom: 0.8pt solid #9CA3AF;
  }}
  td {{
    padding: 4pt 5pt;
    border-bottom: 0.5pt solid #E5E7EB;
    vertical-align: top;
    word-wrap: break-word;
  }}
  td code {{
    font-size: 7.0pt;
    padding: 0.3pt 2pt;
  }}
  tr.kagami-row td {{
    background: #FFF7F5;
  }}

  /* Figures */
  figure.fig {{
    margin: 8pt 0 10pt 0;
    padding: 6pt 6pt 5pt 6pt;
    border: 0.6pt solid #E5E7EB;
    border-radius: 5pt;
    background: #FFFFFF;
    text-align: center;
    break-inside: avoid;
    page-break-inside: avoid;
  }}
  figure.fig svg {{
    width: 100%;
    height: auto;
    max-height: 82mm;
    display: block;
    margin: 0 auto;
  }}
  figure.fig figcaption {{
    font-family: {ui_font};
    font-size: 7.8pt;
    color: #4B5563;
    margin-top: 4pt;
  }}

  /* Math */
  .math-block {{
    margin: 8pt 0;
    padding: 7pt 10pt;
    background: #FAF9F6;
    border-radius: 4pt;
    text-align: center;
    font-size: 9.8pt;
    break-inside: avoid;
    page-break-inside: avoid;
  }}
  .math-inline {{
    font-family: {body_font};
    white-space: nowrap;
  }}
</style>
</head>
<body>
  <header class="masthead">
    <div class="badge">{badge}</div>
    <h1>{html.escape(title)}</h1>
    <div class="meta-box">
      {meta_html}
    </div>
  </header>
  <main>
    {body_html}
  </main>
</body>
</html>'''


def render_pdf(md_path: Path, pdf_path: Path, lang: str):
    html_str = build_html(md_path, lang)
    with tempfile.NamedTemporaryFile("w", suffix=".html", delete=False, encoding="utf-8") as tf:
        tf.write(html_str)
        html_file = Path(tf.name)

    try:
        cmd = [
            CHROME_BIN,
            "--headless=new",
            "--no-sandbox",
            "--disable-gpu",
            "--disable-dev-shm-usage",
            "--no-pdf-header-footer",
            f"--print-to-pdf={pdf_path}",
            f"file://{html_file}",
        ]
        subprocess.run(cmd, check=True, capture_output=True, text=True)
        print(f"Built {pdf_path.relative_to(ROOT)} ({pdf_path.stat().st_size // 1024} KiB)")
    finally:
        html_file.unlink(missing_ok=True)


def main():
    render_pdf(DOCS / "TECHNICAL_REPORT.md", DOCS / "Kagami_Technical_Report_EN.pdf", "en")
    render_pdf(DOCS / "TECHNICAL_REPORT.zh-CN.md", DOCS / "Kagami_Technical_Report_ZH.pdf", "zh")


if __name__ == "__main__":
    main()

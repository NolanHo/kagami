#!/usr/bin/env python3
# Copyright 2026 NolanHo
# SPDX-License-Identifier: Apache-2.0
"""
Builds publication-grade academic English and Chinese PDF Technical Reports from
`docs/TECHNICAL_REPORT.md` and `docs/TECHNICAL_REPORT.zh-CN.md` using
headless Google Chrome with:
  - Classic LaTeX / arXiv / USENIX academic typography (centered title & abstract,
    italic running header, centered page numbers, booktabs rules, numbered equations)
  - Zero repository URLs or marketing chrome inside the paper
  - Crisp vector inline SVGs (Fig 1-6 + localized architecture schematic)
  - Native Chromium MathML for all display equations & crisp HTML math inline
"""

import html
import re
import subprocess
import tempfile
from pathlib import Path

from markdown_it import MarkdownIt

ROOT = Path(__file__).resolve().parent.parent
DOCS = ROOT / "docs"
CHROME_BIN = "/usr/bin/google-chrome"


def render_architecture_svg(lang: str) -> str:
    """Clean black/slate/crimson academic block diagram replacing the Mermaid block."""
    if lang == "zh":
        t_host = "跨平台主机端 (Linux wlroots · Windows 11 DXGI)"
        t_wire = "5 GHz Wi-Fi 6 · QUIC v1"
        t_client = "原生客户端 (macOS Metal · Windows 11 WinUI 3)"
        n_app = ("Linux / Windows 应用", "无头沙箱 / 虚拟屏 (0% 待机 GPU)")
        n_comp = ("零拷贝显存捕获层", "wlroots DCC DMA-BUF / DXGI 脏矩形")
        n_enc = ("显存直连硬件编码", "libva 32-ROI / D3D11VP + AMF")
        n_cls = ("语义分类 + 滚动 ST-444", "64x64 瓦片 · QOI-CbCr · 跳帧")
        n_sched = ("跨层 QUIC 调度器", "mini-GCC + Gilbert-Elliott RS-FEC")
        n_ctrl = ("0x01/0x02 控制与输入面", "Priority-100 · 动态分辨率 / HiDPI")
        n_rx = ("跨平台 QUIC 传输核心", "Swift Network / .NET MsQuic + FEC")
        n_vt = ("硬件零拷贝解码", "VideoToolbox / D3D11VA (0.52 ms)")
        n_st = ("ST-444 解码 + 显存平移", "Metal Blit / D3D11 CopyRegion")
        n_mtl = ("单 Pass 4:4:4 融合", "Metal / HLSL 5.0 BT.709")
        n_win = ("原生桌面 / 无根窗口", "1:1 任意分辨率 + 0 ms 光标")
        n_pll = ("VSync 锁相 + 反馈回路", "CVDisplayLink / 突发丢包估计")
        lbl_dma = "DMA-BUF / D3D11"
        lbl_wire_m = "0x10 / 0x20 FEC"
        lbl_wire_c = "0x01/0x02 可靠流"
    else:
        t_host = "Cross-Platform Host (Linux wlroots · Win11 DXGI)"
        t_wire = "5 GHz Wi-Fi 6 · QUIC v1"
        t_client = "Native Clients (macOS Metal · Win11 WinUI 3)"
        n_app = ("Linux / Windows App", "Headless / Virtual Display (0% Idle)")
        n_comp = ("Zero-Copy GPU Capture", "wlroots DMA-BUF / DXGI Dirty Rects")
        n_enc = ("Direct VRAM HW Encode", "libva 32-ROI / D3D11VP + AMF/NVENC")
        n_cls = ("Classifier + Scroll ST-444", "64x64 · QOI-CbCr · Idle Skip")
        n_sched = ("Cross-Layer QUIC Scheduler", "mini-GCC + Gilbert-Elliott RS-FEC")
        n_ctrl = ("0x01/0x02 Control & Input", "Priority-100 · Dynamic Resize / DPI")
        n_rx = ("Cross-OS QUIC Core", "Swift Network / .NET MsQuic + FEC")
        n_vt = ("Zero-Copy HW Decode", "VideoToolbox / D3D11VA (0.52 ms)")
        n_st = ("ST-444 + GPU Shift", "Metal Blit / D3D11 CopyRegion")
        n_mtl = ("Single-Pass 4:4:4 Fusion", "Metal / HLSL 5.0 BT.709")
        n_win = ("Native / Rootless Window", "Arbitrary WxH + 0 ms Cursor")
        n_pll = ("VSync PLL & Telemetry", "CVDisplayLink + Burst Loss Stats")
        lbl_dma = "DMA-BUF / D3D11"
        lbl_wire_m = "0x10 / 0x20 FEC"
        lbl_wire_c = "0x01/0x02 Pri-100"

    def box(x, y, w, h, title, sub, fill="#FFFFFF", stroke="#475569", lw="1.0"):
        return "\n  ".join([
            f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="3" fill="{fill}" stroke="{stroke}" stroke-width="{lw}"/>',
            f'<text x="{x+7}" y="{y+15}" class="bt">{html.escape(title)}</text>',
            f'<text x="{x+7}" y="{y+27.5}" class="bs">{html.escape(sub)}</text>',
        ])

    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 760 278" width="760" height="278">
  <defs>
    <marker id="arr" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="5.5" markerHeight="5.5" orient="auto-start-reverse">
      <path d="M 0 1.2 L 10 5 L 0 8.8 z" fill="#334155"/>
    </marker>
    <marker id="arrR" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="5.5" markerHeight="5.5" orient="auto-start-reverse">
      <path d="M 0 1.2 L 10 5 L 0 8.8 z" fill="#B91C1C"/>
    </marker>
  </defs>
  <style>
    .hdr {{ font: 600 9.6px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #111827; }}
    .whdr {{ font: 600 8.4px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #0F766E; }}
    .bt {{ font: 600 8.6px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #111827; }}
    .bs {{ font: 400 7.4px "Noto Sans CJK SC", "Noto Sans", sans-serif; fill: #4B5563; }}
    .lbl {{ font: 500 7.3px "Noto Sans Mono", monospace; fill: #334155; }}
  </style>
  <rect width="760" height="278" fill="#FFFFFF"/>

  <rect x="8" y="8" width="332" height="262" rx="4" fill="#FAFAFA" stroke="#94A3B8" stroke-width="1.0" stroke-dasharray="4,2"/>
  <text x="18" y="24" class="hdr">{html.escape(t_host)}</text>
  {box(18, 34, 150, 36, n_app[0], n_app[1])}
  {box(180, 34, 150, 36, n_comp[0], n_comp[1], stroke="#B91C1C", lw="1.2")}
  {box(18, 94, 150, 36, n_enc[0], n_enc[1], stroke="#B91C1C", lw="1.2")}
  {box(180, 94, 150, 36, n_cls[0], n_cls[1], stroke="#0F766E", lw="1.2")}
  {box(18, 156, 312, 36, n_sched[0], n_sched[1], fill="#FEF2F2", stroke="#B91C1C", lw="1.2")}
  {box(18, 218, 312, 36, n_ctrl[0], n_ctrl[1], fill="#F0FDFA", stroke="#0F766E", lw="1.1")}

  <rect x="350" y="8" width="60" height="262" rx="4" fill="#F8FAFC" stroke="#CBD5E1" stroke-dasharray="3,3"/>
  <text x="380" y="139" transform="rotate(-90 380 139)" text-anchor="middle" class="whdr">{html.escape(t_wire)}</text>

  <rect x="420" y="8" width="332" height="262" rx="4" fill="#FAFAFA" stroke="#94A3B8" stroke-width="1.0" stroke-dasharray="4,2"/>
  <text x="430" y="24" class="hdr">{html.escape(t_client)}</text>
  {box(430, 34, 312, 36, n_rx[0], n_rx[1], stroke="#0F766E", lw="1.1")}
  {box(430, 94, 150, 36, n_vt[0], n_vt[1])}
  {box(592, 94, 150, 36, n_st[0], n_st[1], stroke="#B91C1C", lw="1.2")}
  {box(430, 156, 150, 36, n_mtl[0], n_mtl[1], fill="#FEF2F2", stroke="#B91C1C", lw="1.2")}
  {box(592, 156, 150, 36, n_win[0], n_win[1], stroke="#0F766E", lw="1.1")}
  {box(430, 218, 312, 36, n_pll[0], n_pll[1], fill="#EFF6FF", stroke="#3B82F6", lw="1.1")}

  <line x1="168" y1="52" x2="178" y2="52" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <path d="M 225 70 L 225 81 L 93 81 L 93 92" fill="none" stroke="#B91C1C" stroke-width="1.2" marker-end="url(#arrR)"/>
  <text x="148" y="78" text-anchor="middle" class="lbl" style="fill:#B91C1C">{lbl_dma}</text>
  <line x1="255" y1="70" x2="255" y2="92" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <line x1="93" y1="130" x2="93" y2="154" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <line x1="255" y1="130" x2="255" y2="154" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>

  <path d="M 330 174 L 344 174 L 344 52 L 428 52" fill="none" stroke="#B91C1C" stroke-width="1.3" marker-end="url(#arrR)"/>
  <text x="380" y="45" text-anchor="middle" class="lbl" style="fill:#B91C1C">{lbl_wire_m}</text>
  <line x1="330" y1="230" x2="428" y2="230" stroke="#0F766E" stroke-width="1.2" marker-end="url(#arr)"/>
  <text x="380" y="225" text-anchor="middle" class="lbl" style="fill:#0F766E">{lbl_wire_c}</text>
  <path d="M 430 245 L 336 245 L 336 194" fill="none" stroke="#3B82F6" stroke-width="1.1" stroke-dasharray="3,2" marker-end="url(#arr)"/>

  <path d="M 540 70 L 540 81 L 505 81 L 505 92" fill="none" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <path d="M 632 70 L 632 81 L 667 81 L 667 92" fill="none" stroke="#B91C1C" stroke-width="1.2" marker-end="url(#arrR)"/>
  <line x1="505" y1="130" x2="505" y2="154" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <path d="M 667 130 L 667 143 L 540 143 L 540 154" fill="none" stroke="#B91C1C" stroke-width="1.2" marker-end="url(#arrR)"/>
  <line x1="580" y1="174" x2="590" y2="174" stroke="#334155" stroke-width="1.1" marker-end="url(#arr)"/>
  <line x1="667" y1="192" x2="667" y2="216" stroke="#3B82F6" stroke-width="1.1" marker-end="url(#arr)"/>
</svg>'''


MATHML_BT709 = '''<div class="eq-row">
  <div class="eq-body"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
    <mtable columnalign="right left" rowspacing="0.55em" columnspacing="0.3em">
      <mtr>
        <mtd><mi>Y</mi></mtd>
        <mtd><mo>=</mo><mn>0.2126</mn><msub><mi>R</mi><mn>420</mn></msub><mo>+</mo><mn>0.7152</mn><msub><mi>G</mi><mn>420</mn></msub><mo>+</mo><mn>0.0722</mn><msub><mi>B</mi><mn>420</mn></msub></mtd>
      </mtr>
      <mtr>
        <mtd><mrow><mo>[</mo><mtable><mtr><mtd><msub><mi>R</mi><mn>444</mn></msub></mtd></mtr><mtr><mtd><msub><mi>G</mi><mn>444</mn></msub></mtd></mtr><mtr><mtd><msub><mi>B</mi><mn>444</mn></msub></mtd></mtr></mtable><mo>]</mo></mrow></mtd>
        <mtd><mo>=</mo><msub><mi>clamp</mi><mrow><mo>[</mo><mn>0</mn><mo>,</mo><mn>1</mn><mo>]</mo></mrow></msub><mspace width="0.15em"/><mrow><mo>(</mo><mrow><mo>[</mo><mtable><mtr><mtd><mi>Y</mi></mtd></mtr><mtr><mtd><mi>Y</mi></mtd></mtr><mtr><mtd><mi>Y</mi></mtd></mtr></mtable><mo>]</mo></mrow><mo>+</mo><mrow><mo>[</mo><mtable><mtr><mtd><mn>0</mn></mtd><mtd><mn>1.5748</mn></mtd></mtr><mtr><mtd><mo>−</mo><mn>0.187324</mn></mtd><mtd><mo>−</mo><mn>0.468124</mn></mtd></mtr><mtr><mtd><mn>1.8556</mn></mtd><mtd><mn>0</mn></mtd></mtr></mtable><mo>]</mo></mrow><mrow><mo>[</mo><mtable><mtr><mtd><msub><mi>C</mi><mi>b</mi></msub><mo>−</mo><mn>0.5</mn></mtd></mtr><mtr><mtd><msub><mi>C</mi><mi>r</mi></msub><mo>−</mo><mn>0.5</mn></mtd></mtr></mtable><mo>]</mo></mrow><mo>)</mo></mrow></mtd>
      </mtr>
    </mtable>
  </math></div>
  <div class="eq-num">(1)–(2)</div>
</div>'''

MATHML_FEC_M = '''<div class="eq-row">
  <div class="eq-body"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
    <msup><mi>m</mi><mo>*</mo></msup><mo>=</mo>
    <mo>⌈</mo>
    <mi>k</mi><msub><mi>π</mi><mi>B</mi></msub>
    <mo>+</mo>
    <msub><mi>z</mi><mtext>tier</mtext></msub>
    <msqrt><mrow><mi>k</mi><msub><mi>π</mi><mi>B</mi></msub><mo>(</mo><mn>1</mn><mo>−</mo><msub><mi>π</mi><mi>B</mi></msub><mo>)</mo><mo>(</mo><mn>2</mn><msub><mi>L</mi><mi>b</mi></msub><mo>−</mo><mn>1</mn><mo>)</mo></mrow></msqrt>
    <mo>+</mo>
    <mn>0.5</mn><msub><mi>L</mi><mi>b</mi></msub>
    <mo>⌉</mo>
  </math></div>
  <div class="eq-num">(3)</div>
</div>'''

MATHML_RATE_SPLIT = '''<div class="eq-row">
  <div class="eq-body"><math display="block" xmlns="http://www.w3.org/1998/Math/MathML">
    <msub><mi>R</mi><mi>v</mi></msub><mo>=</mo>
    <mo>⌊</mo><mfrac><msub><mi>B</mi><mtext>gcc</mtext></msub><mrow><mn>1</mn><mo>+</mo><msup><mi>m</mi><mo>*</mo></msup><mo>/</mo><mi>k</mi></mrow></mfrac><mo>⌋</mo>
    <mo>,</mo><mspace width="2em"/>
    <msub><mi>R</mi><mi>f</mi></msub><mo>=</mo><msub><mi>B</mi><mtext>gcc</mtext></msub><mo>−</mo><msub><mi>R</mi><mi>v</mi></msub>
  </math></div>
  <div class="eq-num">(4)</div>
</div>'''


INLINE_MATH_MAP = {
    r"\Delta\text{QP} \approx -14": "ΔQP ≈ −14",
    r"R_v + R_f \le B_{\text{gcc}}": "<i>R</i><sub>v</sub> + <i>R</i><sub>f</sub> ≤ <i>B</i><sub>gcc</sub>",
    r"R_v": "<i>R</i><sub>v</sub>",
    r"R_f": "<i>R</i><sub>f</sub>",
    r"\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}": "MSE Ratio = 10<sup>ΔPSNR/10</sup>",
    r"\text{MSE}^{-1} = 10^{\Delta\text{PSNR}/10}": "MSE<sup>−1</sup> = 10<sup>ΔPSNR/10</sup>",
    r"\text{MSE}^{-1}": "MSE<sup>−1</sup>",
    r"L_b=3": "<i>L</i><sub>b</sub> = 3",
    r"L_b = 3.0": "<i>L</i><sub>b</sub> = 3.0",
    r"L_b=1.2": "<i>L</i><sub>b</sub> = 1.2",
    r"L_b=3.0": "<i>L</i><sub>b</sub> = 3.0",
    r"L_b=4.0": "<i>L</i><sub>b</sub> = 4.0",
    r"L_b": "<i>L</i><sub>b</sub>",
    r"\pi_B": "π<sub>B</sub>",
    r"O(\text{dirty area})": "<i>O</i>(dirty area)",
    r"|\Delta Y| \ge 28": "|Δ<i>Y</i>| ≥ 28",
    r"|\Delta(R-G)| \ge 22": "|Δ(<i>R</i> − <i>G</i>)| ≥ 22",
    r"|\Delta(B-G)| \ge 22": "|Δ(<i>B</i> − <i>G</i>)| ≥ 22",
    r"\Delta \in [-4, +3]": "Δ ∈ [−4, +3]",
    r"Y": "<i>Y</i>",
    r"N": "<i>N</i>",
    r"O(1)": "<i>O</i>(1)",
    r"r = 1/L_b": "<i>r</i> = 1/<i>L</i><sub>b</sub>",
    r"p = \frac{\pi_B r}{1 - \pi_B}": "<i>p</i> = π<sub>B</sub><i>r</i>/(1 − π<sub>B</sub>)",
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
    r"\text{PSNR} = 10 \log_{10}(255^2 / \text{MSE})": "PSNR = 10 log<sub>10</sub>(255<sup>2</sup>/MSE)",
}


def replace_math(md_text: str) -> str:
    def repl_display(m):
        body = m.group(1)
        if "0.2126" in body:
            return "\n" + MATHML_BT709 + "\n"
        if "z_{\\text{tier}}" in body:
            return "\n" + MATHML_FEC_M + "\n"
        if "B_{\\text{gcc}}" in body:
            return "\n" + MATHML_RATE_SPLIT + "\n"
        raise ValueError(f"Unmapped display math block: {body[:60]}")

    text = re.sub(r"\$\$(.*?)\$\$", repl_display, md_text, flags=re.S)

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


def preprocess_markdown(md_text: str, lang: str) -> tuple[str, str, str, str, str]:
    """Splits title, author/date, abstract, and main sections for academic paper rendering."""
    lines = md_text.splitlines()
    title = lines[0].lstrip("# ").strip()
    meta_lines = []
    body_start = 1
    for i in range(1, min(10, len(lines))):
        line = lines[i].strip()
        if line == "---":
            body_start = i + 1
            break
        if line:
            meta_lines.append(line.rstrip("  "))

    author = meta_lines[0].replace("**", "").strip() if meta_lines else ""
    date_line = meta_lines[1].strip() if len(meta_lines) > 1 else ""

    rest = "\n".join(lines[body_start:]).strip()
    # Extract Abstract section up to the next `---`
    abs_match = re.match(r"^##\s+(?:Abstract|摘要)\s*\n(.*?)\n---\s*\n(.*)$", rest, flags=re.S)
    if abs_match:
        abstract_md = replace_math(abs_match.group(1).strip())
        main_md = replace_math(abs_match.group(2).strip())
    else:
        abstract_md = ""
        main_md = replace_math(rest)

    arch_cap = (
        "图 2：Kagami 跨平台端到端数据平面与控制平面架构（支持 Linux wlroots/VA-API 与 Windows 11 DXGI/D3D11 主机，以及 macOS Metal 与 Windows 11 WinUI 3 客户端）。"
        if lang == "zh"
        else "Figure 2: Cross-platform Kagami data and control plane architecture unifying Linux (wlroots/VA-API) and Windows 11 (DXGI/D3D11) hosts with native macOS (Metal) and Windows 11 (WinUI 3/D3D11) clients."
    )
    arch_html = f'<figure class="fig">{render_architecture_svg(lang)}<figcaption>{html.escape(arch_cap)}</figcaption></figure>'
    main_md = re.sub(r"```mermaid.*?```", lambda _: "\n" + arch_html + "\n", main_md, flags=re.S)

    return title, author, date_line, abstract_md, main_md


def inline_svg_images(html_str: str) -> str:
    def repl(m):
        src = m.group(1)
        alt = html.unescape(m.group(2))
        svg_path = DOCS / src
        if svg_path.exists() and svg_path.suffix == ".svg":
            svg_raw = re.sub(r"<\?xml.*?\?>", "", svg_path.read_text(encoding="utf-8")).strip()
            return f'<figure class="fig">{svg_raw}<figcaption>{html.escape(alt)}</figcaption></figure>'
        return m.group(0)

    return re.sub(r'<p><img\s+src="([^"]+)"\s+alt="([^"]*)"\s*/?></p>', repl, html_str)


def build_html(md_path: Path, lang: str) -> str:
    md_text = md_path.read_text(encoding="utf-8")
    title, author, date_line, abstract_md, main_md = preprocess_markdown(md_text, lang)

    md = MarkdownIt("commonmark", {"html": True, "typographer": False}).enable("table")
    abstract_html = md.render(abstract_md)
    body_html = inline_svg_images(md.render(main_md))

    # Style References list cleanly as compact academic bibliography
    ref_heading = "<h2>参考文献</h2>" if lang == "zh" else "<h2>References</h2>"
    if ref_heading in body_html:
        before, after = body_html.split(ref_heading, 1)
        body_html = f'{before}<section class="references">{ref_heading}{after}</section>'

    if lang == "zh":
        body_font = '"Noto Serif CJK SC", "Noto Serif", serif'
        ui_font = '"Noto Sans CJK SC", "Noto Sans", sans-serif'
        mono_font = '"Noto Sans Mono", "Noto Sans Mono CJK SC", monospace'
        run_hdr = "Kagami：选择性 4:4:4 色度融合与跨层 QUIC 远程应用投射"
        abs_title = "摘　要"
        lh = "1.58"
    else:
        body_font = '"Noto Serif", "Liberation Serif", Georgia, serif'
        ui_font = '"Noto Sans", "Liberation Sans", sans-serif'
        mono_font = '"Noto Sans Mono", "DejaVu Sans Mono", monospace'
        run_hdr = "Kagami: Selective 4:4:4 Chroma Fusion and Cross-Layer QUIC for Remote Application Projection"
        abs_title = "Abstract"
        lh = "1.46"

    return f'''<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8"/>
<title>{html.escape(title)}</title>
<style>
  @page {{
    size: A4;
    margin: 20mm 19mm 20mm 19mm;
    @top-center {{
      content: "{run_hdr}";
      font: italic 7.6pt {body_font};
      color: #4B5563;
      border-bottom: 0.4pt solid #D1D5DB;
      padding-bottom: 3pt;
      margin-bottom: 8pt;
    }}
    @bottom-center {{
      content: counter(page);
      font: 400 8.5pt {body_font};
      color: #374151;
    }}
  }}
  @page :first {{
    margin-top: 18mm;
    @top-center {{ content: none; border: none; }}
  }}

  * {{ box-sizing: border-box; }}
  body {{
    font-family: {body_font};
    font-size: 9.5pt;
    line-height: {lh};
    color: #111827;
    margin: 0;
    padding: 0;
  }}

  /* Classic LaTeX / arXiv Centered Title & Abstract Block */
  .paper-title-block {{
    text-align: center;
    margin: 0 auto 14pt auto;
    padding: 6pt 10pt 10pt 10pt;
    border-top: 1.5pt solid #111827;
    border-bottom: 0.6pt solid #111827;
  }}
  .paper-title-block h1 {{
    font-family: {body_font};
    font-size: 15.2pt;
    line-height: 1.28;
    font-weight: 700;
    color: #000000;
    margin: 4pt 0 9pt 0;
  }}
  .paper-author {{
    font-family: {body_font};
    font-size: 10.5pt;
    font-weight: 600;
    color: #111827;
    margin: 0 0 2pt 0;
  }}
  .paper-date {{
    font-family: {body_font};
    font-size: 8.8pt;
    font-style: italic;
    color: #4B5563;
    margin: 0;
  }}

  .abstract-block {{
    width: 90%;
    margin: 10pt auto 14pt auto;
    padding: 0 4pt;
    font-size: 8.75pt;
    line-height: 1.48;
  }}
  .abstract-heading {{
    text-align: center;
    font-family: {body_font};
    font-size: 9.8pt;
    font-weight: 700;
    letter-spacing: 0.04em;
    margin: 0 0 6pt 0;
  }}
  .abstract-block p {{
    margin: 0 0 5pt 0;
    text-align: justify;
  }}

  h2 {{
    font-family: {body_font};
    font-size: 11.8pt;
    font-weight: 700;
    color: #000000;
    margin: 15pt 0 6pt 0;
    padding-bottom: 2pt;
    border-bottom: 0.5pt solid #9CA3AF;
    break-after: avoid;
    page-break-after: avoid;
  }}
  h3 {{
    font-family: {body_font};
    font-size: 10.2pt;
    font-weight: 700;
    color: #111827;
    margin: 11pt 0 4pt 0;
    break-after: avoid;
    page-break-after: avoid;
  }}
  p {{
    margin: 0 0 6.2pt 0;
    text-align: justify;
    orphans: 3;
    widows: 3;
  }}
  ul, ol {{
    margin: 3pt 0 7pt 0;
    padding-left: 16pt;
  }}
  li {{
    margin-bottom: 3.2pt;
    text-align: justify;
  }}
  hr {{
    display: none;
  }}
  code {{
    font-family: {mono_font};
    font-size: 7.9pt;
    color: #111827;
    background: transparent;
  }}

  /* Classic LaTeX booktabs Tables */
  table {{
    width: 100%;
    border-collapse: collapse;
    margin: 9pt 0 11pt 0;
    font-family: {ui_font};
    font-size: 7.45pt;
    line-height: 1.32;
    border-top: 1.1pt solid #111827;
    border-bottom: 1.1pt solid #111827;
  }}
  thead {{ display: table-header-group; }}
  tr {{ break-inside: avoid; page-break-inside: avoid; }}
  th {{
    background: #FFFFFF;
    color: #000000;
    font-weight: 700;
    text-align: left;
    padding: 4.5pt 4.5pt;
    border-bottom: 0.65pt solid #111827;
  }}
  td {{
    padding: 3.6pt 4.5pt;
    border-bottom: 0.35pt solid #E5E7EB;
    vertical-align: top;
    word-wrap: break-word;
  }}
  tbody tr:last-child td {{ border-bottom: none; }}
  td code {{ font-size: 7.1pt; }}

  /* Borderless Academic Figures with Numbered Caption Below */
  figure.fig {{
    margin: 9pt 0 11pt 0;
    padding: 2pt 0;
    text-align: center;
    break-inside: avoid;
    page-break-inside: avoid;
  }}
  figure.fig svg {{
    width: 100%;
    height: auto;
    max-height: 80mm;
    display: block;
    margin: 0 auto;
  }}
  figure.fig figcaption {{
    font-family: {body_font};
    font-size: 8.2pt;
    color: #1F2937;
    margin-top: 4.5pt;
    text-align: center;
  }}

  /* Numbered Display Equations (LaTeX style) */
  .eq-row {{
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin: 8pt 0 9pt 0;
    break-inside: avoid;
    page-break-inside: avoid;
  }}
  .eq-body {{
    flex: 1;
    text-align: center;
    font-size: 9.6pt;
  }}
  .eq-num {{
    width: 34pt;
    text-align: right;
    font-family: {body_font};
    font-size: 8.8pt;
    color: #111827;
  }}
  .math-inline {{
    font-family: {body_font};
    white-space: nowrap;
  }}

  /* Academic Bibliography */
  .references ol {{
    font-size: 8.1pt;
    line-height: 1.42;
    padding-left: 18pt;
    margin-top: 5pt;
  }}
  .references li {{
    margin-bottom: 2.6pt;
  }}
</style>
</head>
<body>
  <header class="paper-title-block">
    <h1>{html.escape(title)}</h1>
    <div class="paper-author">{html.escape(author)}</div>
    <div class="paper-date">{html.escape(date_line)}</div>
  </header>
  <section class="abstract-block">
    <div class="abstract-heading">{abs_title}</div>
    {abstract_html}
  </section>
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

#!/usr/bin/env python3
"""Generate docs/architecture.svg from the real module structure of Backtrack.
The arrows mirror actual call paths in Sources/Backtrack (main -> AppModel ->
CaptureEngine -> ReplayRing/Recorder -> Library/Editor/Share). Stdlib only."""
W, H = 1200, 700
BG, BOX, EDGE, TXT, SUB, ARW = "#101418", "#161d26", "#7fb4ff", "#e8eef6", "#9fb3c8", "#7fb4ff"
boxes = [
    (40, 520, 340, 120, "main.swift", "AppDelegate / menu / window", "Carbon hotkey install"),
    (40, 320, 340, 120, "MainView.swift", "SwiftUI shell", "HUD, meters, panels"),
    (440, 420, 340, 220, "AppModel.swift", "@Published state hub", "permission preflight", "buffered seconds/bytes"),
    (440, 120, 340, 200, "CaptureEngine.swift", "SCStream -> VTCompressionSession", "strict CFR slot grid", "gap fill by repeating last frame", "fan-out on sinkQ"),
    (860, 420, 300, 110, "ReplayRing", "ring buffer", "disk or in-memory"),
    (860, 290, 300, 110, "Recorder (Media.swift)", "mux video + Int16 audio"),
    (860, 120, 300, 130, "Library.swift", "clips, Finder-tag favorites", "share links, trash, rename"),
    (440, 40, 340, 120, "Editor.swift", "EditState snapshots", "trim / split / delete, undo-redo"),
    (860, 40, 300, 120, "Share.swift", "catbox.moe upload, link"),
]
arrows = [(210, 520, 210, 440, ""),
          (380, 380, 440, 460, ""),
          (610, 420, 610, 320, "start/stop capture"),
          (780, 440, 860, 475, "encoded frames"),
          (780, 340, 860, 345, "saved clip"),
          (860, 220, 780, 160, "list / open"),
          (610, 120, 610, 160, ""),
          (780, 100, 860, 100, "export")]

def esc(s): return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
out = [f"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{W}\" height=\"{H}\" viewBox=\"0 0 {W} {H}\">",
       f"<rect width=\"{W}\" height=\"{H}\" fill=\"{BG}\"/>",
       f"<text x=\"{W/2}\" y=\"40\" fill=\"{TXT}\" font-size=\"30\" font-weight=\"bold\" text-anchor=\"middle\" font-family=\"-apple-system,Segoe UI,Helvetica,Arial,sans-serif\">Backtrack architecture</text>",
       f"<text x=\"{W/2}\" y=\"66\" fill=\"{SUB}\" font-size=\"15\" text-anchor=\"middle\" font-family=\"monospace\">generated from Sources/Backtrack by scripts/arch_diagram.py</text>"]
for x, y, w, h, *lines in boxes:
    out.append(f"<rect x=\"{x}\" y=\"{y}\" width=\"{w}\" height=\"{h}\" rx=\"12\" fill=\"{BOX}\" stroke=\"{EDGE}\" stroke-width=\"2\"/>")
    out.append(f"<text x=\"{x+w/2}\" y=\"{y+30}\" fill=\"{TXT}\" font-size=\"19\" font-weight=\"bold\" text-anchor=\"middle\" font-family=\"-apple-system,Segoe UI,Helvetica,Arial,sans-serif\">{esc(lines[0])}</text>")
    for i, ln in enumerate(lines[1:]):
        out.append(f"<text x=\"{x+w/2}\" y=\"{y+56+i*24}\" fill=\"{SUB}\" font-size=\"15\" text-anchor=\"middle\" font-family=\"-apple-system,Segoe UI,Helvetica,Arial,sans-serif\">{esc(ln)}</text>")
for x1, y1, x2, y2, lbl in arrows:
    out.append(f"<line x1=\"{x1}\" y1=\"{y1}\" x2=\"{x2}\" y2=\"{y2}\" stroke=\"{ARW}\" stroke-width=\"2\" marker-end=\"url(#ah)\"/>")
    if lbl:
        out.append(f"<text x=\"{(x1+x2)/2}\" y=\"{(y1+y2)/2 - 8}\" fill=\"{SUB}\" font-size=\"13\" font-style=\"italic\" text-anchor=\"middle\" font-family=\"sans-serif\">{esc(lbl)}</text>")
out.append("<defs><marker id=\"ah\" markerWidth=\"10\" markerHeight=\"8\" refX=\"9\" refY=\"4\" orient=\"auto\"><path d=\"M0,0 L10,4 L0,8 z\" fill=\"" + ARW + "\"/></marker></defs></svg>")
open("docs/architecture.svg", "w").write("\n".join(out))
print("wrote docs/architecture.svg")

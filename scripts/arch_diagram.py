<svg xmlns="http://www.w3.org/2000/svg" width="1240" height="840" viewBox="0 0 1240 840">
<rect width="1240" height="840" fill="#101418"/>
<text x="620.0" y="46" fill="#e8eef6" font-size="30" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Backtrack architecture</text>
<text x="620.0" y="74" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="monospace">generated from Sources/Backtrack by scripts/arch_diagram.py</text>
<rect x="40" y="120" width="300" height="110" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="190.0" y="154" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">main.swift</text>
<text x="190.0" y="182" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">AppDelegate / menu / window</text>
<text x="190.0" y="206" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Carbon hotkey install</text>
<rect x="400" y="120" width="300" height="110" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="550.0" y="154" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">MainView.swift</text>
<text x="550.0" y="182" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">SwiftUI shell</text>
<text x="550.0" y="206" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">HUD, meters, panels</text>
<rect x="760" y="120" width="440" height="130" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="980.0" y="154" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">AppModel.swift</text>
<text x="980.0" y="182" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">@Published state hub</text>
<text x="980.0" y="206" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">permission preflight</text>
<text x="980.0" y="230" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">buffered seconds/bytes</text>
<rect x="400" y="310" width="360" height="210" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="580.0" y="344" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">CaptureEngine.swift</text>
<text x="580.0" y="372" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">SCStream -&gt; VTCompressionSession</text>
<text x="580.0" y="396" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">strict CFR slot grid</text>
<text x="580.0" y="420" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">gap fill by repeating last frame</text>
<text x="580.0" y="444" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">fan-out on sinkQ</text>
<rect x="880" y="310" width="320" height="100" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="1040.0" y="344" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">ReplayRing</text>
<text x="1040.0" y="372" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">ring buffer</text>
<text x="1040.0" y="396" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">disk or in-memory</text>
<rect x="880" y="430" width="320" height="100" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="1040.0" y="464" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Recorder (Media.swift)</text>
<text x="1040.0" y="492" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">mux video + Int16 audio</text>
<rect x="400" y="560" width="360" height="110" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="580.0" y="594" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Editor.swift</text>
<text x="580.0" y="622" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">EditState snapshots</text>
<text x="580.0" y="646" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">trim / split / delete, undo-redo</text>
<rect x="880" y="560" width="320" height="110" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="1040.0" y="594" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Library.swift</text>
<text x="1040.0" y="622" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">clips, Finder-tag favorites</text>
<text x="1040.0" y="646" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">share links, trash, rename</text>
<rect x="400" y="710" width="360" height="100" rx="12" fill="#161d26" stroke="#7fb4ff" stroke-width="2"/>
<text x="580.0" y="744" fill="#e8eef6" font-size="19" font-weight="bold" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">Share.swift</text>
<text x="580.0" y="772" fill="#9fb3c8" font-size="15" text-anchor="middle" font-family="-apple-system,Segoe UI,Helvetica,Arial,sans-serif">catbox.moe upload, link</text>
<line x1="340" y1="175" x2="400" y2="175" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<line x1="700" y1="175" x2="760" y2="175" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<line x1="880" y1="250" x2="640" y2="310" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<text x="760.0" y="270.0" fill="#9fb3c8" font-size="12" font-style="italic" text-anchor="middle" font-family="sans-serif">start/stop capture</text>
<line x1="760" y1="350" x2="880" y2="350" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<text x="820.0" y="340.0" fill="#9fb3c8" font-size="12" font-style="italic" text-anchor="middle" font-family="sans-serif">encoded frames</text>
<line x1="760" y1="450" x2="880" y2="470" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<text x="820.0" y="450.0" fill="#9fb3c8" font-size="12" font-style="italic" text-anchor="middle" font-family="sans-serif">saved clip</text>
<line x1="1040" y1="530" x2="1040" y2="560" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<line x1="880" y1="605" x2="760" y2="605" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<text x="820.0" y="595.0" fill="#9fb3c8" font-size="12" font-style="italic" text-anchor="middle" font-family="sans-serif">open clip</text>
<line x1="580" y1="670" x2="580" y2="710" stroke="#7fb4ff" stroke-width="2" marker-end="url(#ah)"/>
<text x="580.0" y="680.0" fill="#9fb3c8" font-size="12" font-style="italic" text-anchor="middle" font-family="sans-serif">export</text>
<defs><marker id="ah" markerWidth="10" markerHeight="8" refX="9" refY="4" orient="auto"><path d="M0,0 L10,4 L0,8 z" fill="#7fb4ff"/></marker></defs></svg>
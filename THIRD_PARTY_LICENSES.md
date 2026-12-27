# Third-Party Licenses & Notices

PaperTerm (`Copyright © 2026 Jiahao Li`) is licensed under the **GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`)** — see [LICENSE](LICENSE).

This document lists the third-party software, libraries, fonts, and runtime peer components statically linked into, bundled with, or invoked by PaperTerm, together with their copyright notices, licenses, and Corresponding Source pointers required under AGPLv3 §6 and upstream license terms.

---

## Required Third-Party Acknowledgements

- **The FreeType Project (FTL):** Portions of this software are copyright © 2026 The FreeType Project ([www.freetype.org](https://www.freetype.org/)). All rights reserved.
- **Independent JPEG Group (IJG):** This software is based in part on the work of the Independent JPEG Group.
- **SIL Open Font License 1.1:** Embedded font families listed below remain licensed under the SIL Open Font License, Version 1.1 (reproduced in full at the end of this document), may not be sold by themselves, and retain their respective Reserved Font Names.

---

## 1. MuPDF 1.28.7 (Statically Linked)

- **Project:** [MuPDF](https://mupdf.com/) by Artifex Software, Inc.
- **Version:** `1.28.7`
- **License:** `AGPL-3.0-or-later` (dual-licensed commercially by Artifex Software, Inc.)
- **Corresponding Source:**
  - Archive: `https://mupdf.com/downloads/archive/mupdf-1.28.7-source.tar.gz`
  - SHA-256: `4052527c5064dc15033f8c2d842665afd409be520c9f52945ef703e5dec9d3ea`
  - Build script: `scripts/build-mupdf.sh`

### 1.1 Third-Party C/C++ Libraries Compiled into `libmupdf_all.a`

| Component | Version / Release | License | Copyright / Attribution |
| --- | --- | --- | --- |
| `jbig2dec` | bundled in MuPDF 1.28.7 | `AGPL-3.0-or-later` | Copyright Artifex Software, Inc. |
| `extract` | bundled in MuPDF 1.28.7 | `AGPL-3.0-or-later` | Copyright Artifex Software, Inc. |
| `brotli` | bundled in MuPDF 1.28.7 | `MIT` | Copyright (c) 2009, 2010, 2013-2016 The Brotli Authors |
| `cmark-gfm` | bundled in MuPDF 1.28.7 | `BSD-2-Clause` | Copyright (c) 2014 John MacFarlane; GitHub, Inc. |
| `freetype` | `2.14.3` | `FTL` or `GPL-2.0-or-later` | Copyright © 1996-2026 David Turner, Robert Wilhelm, Werner Lemberg, and The FreeType Project |
| `gumbo-parser` | bundled in MuPDF 1.28.7 | `Apache-2.0` | Copyright Google Inc. |
| `harfbuzz` | bundled in MuPDF 1.28.7 | `MIT` (Old MIT) | Copyright © HarfBuzz Contributors (Google, Behdad Esfahbod, Red Hat, SIL International, Adobe, et al.) |
| `lcms2` (Little CMS) | bundled in MuPDF 1.28.7 | `MIT` | Copyright (c) 2023 Marti Maria Saguer |
| `libjpeg` | Release 10 (25-Jan-2026) | `IJG` | Copyright (C) 1991-2026 Thomas G. Lane, Guido Vollbeding (Independent JPEG Group) |
| `mujs` | bundled in MuPDF 1.28.7 | `ISC` | Copyright (c) 2013-2020 Artifex Software, Inc. |
| `openjpeg` | bundled in MuPDF 1.28.7 | `BSD-2-Clause` | Copyright (c) 2001-2014 Université catholique de Louvain (UCL) & OpenJPEG Contributors |
| `zlib` | `1.3.2` | `Zlib` | Copyright (C) 1995-2026 Jean-loup Gailly and Mark Adler |

### 1.2 Embedded Fonts, CMaps & Hyphenation Resources in MuPDF

| Resource | License | Copyright / Reserved Font Names |
| --- | --- | --- |
| URW Nimbus Base-14 Fonts | `OFL-1.1` | Copyright 2016 (URW)++ Design & Development |
| Google Noto Fonts | `OFL-1.1` | Copyright Google LLC (Noto Project Authors) |
| SIL Charis Fonts | `OFL-1.1` | Copyright (c) 1997-2014 SIL International — Reserved Font Names: `"Charis"`, `"SIL"` |
| Han CJK (`SourceHanSerif`) | `OFL-1.1` | Copyright Adobe Systems Incorporated & contributors |
| `DroidSansFallback.ttf` / `DroidSansFallbackFull.ttf` | `Apache-2.0` | Copyright Android Open Source Project / Ascender Corporation |
| Adobe CMap Resources (`resources/cmaps/*`) | `BSD-3-Clause` | Copyright 1990-2015 Adobe Systems Incorporated |
| TeX Hyphenation Tables (`resources/hyphen/*`) | Permissive / LPPL / MIT / BSD | Various hyphenation pattern authors (full notices in MuPDF source `resources/hyphen/license/`) |

---

## 2. `Lakr233/libghostty-spm` & Upstream `ghostty-org/ghostty`

### 2.1 `Lakr233/libghostty-spm` (SwiftPM Wrapper, Themes & Shell Integration)

- **Repository:** <https://github.com/Lakr233/libghostty-spm>
- **Pinned Revision:** `02251de7ba9568b299058ab799e61adb4e068682` (framework artifact revision `5a46e0cd370b139ca8c5f59ccf85ac1fafaa419d`)
- **License:** `MIT`
- **Copyright:** `Copyright (c) 2026 @Lakr233`
- **Included Components:** `GhosttyKit.xcframework`, `GhosttyTerminal`, `GhosttyTheme` (color schemes derived from iTerm2-Color-Schemes, MIT), and MIT-licensed bash/zsh shell integration (`bash-preexec.sh`, MIT).

### 2.2 Upstream `ghostty-org/ghostty` (`libghostty.a`)

- **Repository:** <https://github.com/ghostty-org/ghostty>
- **Pinned Revision:** `5123a918e0fcac363bbeeb8fbb906a72eaa7a6d8` (built with `libghostty-spm`'s `ghostty/source.patch`, SHA-256 `eb4bfd6e10cef3619763859b46561112e766dfd9c68f90b3cd3f340b17982a43`)
- **License:** `MIT`
- **Copyright:** `Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors`

### 2.3 Statically Embedded Dependencies & Fonts Inside `libghostty.a`

| Component | Version | License | Notes |
| --- | --- | --- | --- |
| FreeType | bundled in `libghostty` | `FTL` or `GPL-2.0-or-later` | Portions copyright © The FreeType Project (`www.freetype.org`) |
| `libpng` | `1.6.43` | `libpng-2.0` | Copyright (c) libpng authors (Glenn Randers-Pehrson, Cosmin Truta, et al.) |
| `zlib` | `1.3.1` | `Zlib` | Copyright (C) 1995-2024 Jean-loup Gailly and Mark Adler |
| `Oniguruma` | bundled in `libghostty` | `BSD-2-Clause` | Copyright (c) K.Kosako |
| `Highway` | bundled in `libghostty` | `Apache-2.0` / `BSD-3-Clause` | Copyright Google LLC |
| `simdutf` | bundled in `libghostty` | `Apache-2.0` / `MIT` | Copyright Daniel Lemire and simdutf contributors |
| `Kawkab Mono` / Adobe Source Fonts | bundled in `libghostty` | `OFL-1.1` | Preserves respective Reserved Font Names under SIL OFL 1.1 |
| `Symbols Nerd Font` | `3.4.0` | `MIT` | Copyright Ryan L McIntyre & Nerd Fonts contributors |

---

## 3. `Lakr233/DisplayLink`

- **Repository:** <https://github.com/Lakr233/DisplayLink>
- **Version:** `3.0.2` (revision `dbe72cc026bed8996c3a0c01f1ad12720770afbd`)
- **License:** `MIT`
- **Copyright:** `Copyright (c) 2024 Lakr Aream`

---

## 4. Bundled Offline MathJax (`Resources/PiExtension/mathjax-tex-svg.cjs`)

- **Project:** [MathJax](https://www.mathjax.org/)
- **Version:** `3.2.2`
- **License:** `Apache-2.0`
- **Copyright:** `Copyright (c) The MathJax Consortium`
- **Usage:** Bundled offline CommonJS helper used by `Resources/PiExtension/math-renderer.ts` to convert LaTeX display equations into SVG before rasterization via MuPDF for Kitty Graphics terminal display.

---

## 5. Bundled Terminal Fonts (`Contents/Resources/Fonts/`)

- **Family:** [LXGW WenKai Mono](https://github.com/lxgw/LxgwWenKai) (`LXGWWenKaiMono-Regular.ttf`, `LXGWWenKaiMono-Medium.ttf`)
- **Version:** `v1.501`
- **License:** `OFL-1.1` (SIL Open Font License, Version 1.1 — reproduced at the end of this document)
- **Copyright:** `Copyright 2020-2024 LXGW (lxgw) & Fontworks Inc. (Klee One)`
- **Reserved Font Names:** `"LXGW WenKai"`, `"LXGW WenKai Mono"`, `"Klee"`
- **Usage:** Embedded in `PaperTerm.app/Contents/Resources/Fonts/` and registered process-locally via `ATSApplicationFontsPath` for out-of-the-box CJK + Latin terminal typography.

---

## 6. Bundled Standalone Agent Runtime (`Contents/Resources/Runtime/`)

### 6.1 Node.js Runtime (`Runtime/bin/node`)

- **Project:** [Node.js](https://nodejs.org/)
- **Version:** `22.24.0`
- **License:** `MIT` (plus included V8 BSD-3-Clause, libuv MIT, OpenSSL Apache-2.0, ICU Unicode-3.0, and zlib components per upstream Node.js `LICENSE`)
- **Usage:** Standalone macOS executable bundled inside `PaperTerm.app/Contents/Resources/Runtime/bin/node` to run the bundled `pi` CLI without requiring a system Node.js installation.

### 6.2 `@earendil-works/pi-coding-agent` (`Runtime/pi-agent/`)

- **Package:** [`@earendil-works/pi-coding-agent`](https://github.com/earendil-works/pi) (`pi` CLI, together with `@earendil-works/pi-ai`, `@earendil-works/pi-agent-core`, `@earendil-works/pi-tui`, and transitive npm dependencies)
- **Version:** `1.7.0`
- **License:** `MIT`
- **Usage:** Bundled inside `PaperTerm.app/Contents/Resources/Runtime/pi-agent/` and launched in a PTY by `TerminalKit` (users may also opt into a system-installed `pi` in Settings). `Resources/PiExtension/paper-term-zotero.ts` loads into `pi` at runtime.

---

## 7. Reproduced License Texts

### MIT License (Applies to `libghostty-spm`, `ghostty`, `DisplayLink`, `brotli`, `lcms2`, `Symbols Nerd Font`, and `pi`)

```text
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Zlib License (Applies to `zlib` in MuPDF and `libghostty`)

```text
Copyright (C) 1995-2026 Jean-loup Gailly and Mark Adler

This software is provided 'as-is', without any express or implied
warranty. In no event will the authors be held liable for any damages
arising from the use of this software.

Permission is granted to anyone to use this software for any purpose,
including commercial applications, and to alter it and redistribute it
freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not
   claim that you wrote the original software. If you use this software
   in a product, an acknowledgment in the product documentation would be
   appreciated but is not required.
2. Altered source versions must be plainly marked as such, and must not be
   misrepresented as being the original software.
3. This notice may not be removed or altered from any source distribution.
```

### SIL Open Font License Version 1.1 (Applies to Embedded OFL Fonts in MuPDF & `libghostty`)

```text
-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and derivatives,
however, cannot be released under any other type of license. The
requirement for fonts to remain under this license does not apply
to any document created using the fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components as
distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributed to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the corresponding
Copyright Holder. This restriction only applies to the primary font name as
presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to promote, endorse or advertise any
Modified Version, except to acknowledge the contribution(s) of the
Copyright Holder(s) and the Author(s) or with their explicit written
permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and must not be
distributed under any other license. The requirement for fonts to
remain under this license does not apply to any document created
using the Font Software.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```

---

## 7. Corresponding Source Offer (GNU AGPLv3 §6)

Complete corresponding source code for PaperTerm and its statically linked AGPLv3 dependencies can be obtained from:

- **PaperTerm:** <https://github.com/l1jiahao/PaperTerm>
- **MuPDF 1.28.7:** <https://mupdf.com/downloads/archive/mupdf-1.28.7-source.tar.gz>
- **`libghostty-spm` (`02251de7ba9568b299058ab799e61adb4e068682`):** <https://github.com/Lakr233/libghostty-spm>
- **`ghostty` (`5123a918e0fcac363bbeeb8fbb906a72eaa7a6d8`):** <https://github.com/ghostty-org/ghostty>
- **`DisplayLink` (`3.0.2`):** <https://github.com/Lakr233/DisplayLink>

For licensing inquiries, contact **Jiahao Li** at `argonli.ai@gmail.com`.

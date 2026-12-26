#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_FILE="${ROOT_DIR}/Resources/PiExtension/mathjax-tex-svg.cjs"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

cd "${WORK_DIR}"
npm init -y >/dev/null 2>&1
npm install --no-audit --no-fund mathjax-full@3 esbuild >/dev/null 2>&1

cat > entry.mjs <<'EOF'
import { mathjax } from "mathjax-full/js/mathjax.js";
import { TeX } from "mathjax-full/js/input/tex.js";
import { SVG } from "mathjax-full/js/output/svg.js";
import { liteAdaptor } from "mathjax-full/js/adaptors/liteAdaptor.js";
import { RegisterHTMLHandler } from "mathjax-full/js/handlers/html.js";
import { AllPackages } from "mathjax-full/js/input/tex/AllPackages.js";

const adaptor = liteAdaptor();
RegisterHTMLHandler(adaptor);

const tex = new TeX({
    packages: AllPackages.filter((pkg) => pkg !== "bussproofs"),
});

const svg = new SVG({
    fontCache: "none",
});

const htmlDoc = mathjax.document("", {
    InputJax: tex,
    OutputJax: svg,
});

/**
 * Converts a LaTeX math expression into a standalone SVG string with explicit logical pixel
 * dimensions, pure white canvas matching Ghostty, subtle left accent bar, and crisp dark ink.
 */
export function renderTexToSvg(latex, options = {}) {
    const display = options.display !== false;
    const emPx = options.emPx ?? 18;
    const padX = options.padX ?? 14;
    const padY = options.padY ?? 10;
    const color = options.color ?? "#1F2328";
    const bgColor = options.bgColor ?? "#FFFFFF";
    const accentColor = options.accentColor ?? "#D0D7DE";

    const node = htmlDoc.convert(latex, {
        display,
        em: emPx,
        ex: emPx * 0.5,
        containerWidth: 80 * emPx,
    });

    const raw = adaptor.innerHTML(node);
    const svgMatch = raw.match(/<svg\b[^>]*>[\s\S]*<\/svg>/);
    if (!svgMatch) {
        return null;
    }

    const svgMarkup = svgMatch[0];
    const vbMatch = svgMarkup.match(/viewBox="([^"]+)"/);
    if (!vbMatch) {
        return null;
    }
    const vbParts = vbMatch[1].trim().split(/\s+/).map(Number);
    if (vbParts.length !== 4 || vbParts.some((n) => !Number.isFinite(n))) {
        return null;
    }
    const [vbX, vbY, vbW, vbH] = vbParts;
    if (vbW <= 0 || vbH <= 0) {
        return null;
    }

    const contentW = Math.max(8, (vbW / 1000.0) * emPx);
    const contentH = Math.max(8, (vbH / 1000.0) * emPx);
    const totalW = Math.ceil(contentW + padX * 2);
    const totalH = Math.ceil(contentH + padY * 2);

    const inner = svgMarkup
        .replace(/^<svg\b[^>]*>/, "")
        .replace(/<\/svg>$/, "")
        .replaceAll("currentColor", color);

    const scale = emPx / 1000.0;
    const tx = padX - vbX * scale;
    const ty = padY - vbY * scale;
    const barY = Math.max(3, Math.round(padY * 0.45));
    const barH = Math.max(8, totalH - barY * 2);

    const finalSvg = [
        `<svg xmlns="http://www.w3.org/2000/svg" width="${totalW}" height="${totalH}" viewBox="0 0 ${totalW} ${totalH}">`,
        `<rect width="${totalW}" height="${totalH}" fill="${bgColor}"/>`,
        `<rect x="1" y="${barY}" width="2.5" height="${barH}" rx="1.25" fill="${accentColor}"/>`,
        `<g transform="translate(${tx.toFixed(2)}, ${ty.toFixed(2)}) scale(${scale.toFixed(5)})" fill="${color}" stroke="${color}">`,
        inner,
        `</g>`,
        `</svg>`,
    ].join("");

    return { svg: finalSvg, width: totalW, height: totalH, emPx };
}
EOF

node -e '
const esbuild = require("esbuild");
esbuild.build({
    entryPoints: ["entry.mjs"],
    bundle: true,
    format: "cjs",
    platform: "node",
    minify: true,
    outfile: process.argv[1],
    plugins: [{
        name: "stub-mathjax-version",
        setup(build) {
            build.onLoad({ filter: /components\/version\.js$/ }, () => ({
                contents: "export const VERSION = \"3.2.2\";",
                loader: "js",
            }));
        },
    }],
}).catch((err) => { console.error(err); process.exit(1); });
' "${OUT_FILE}"

echo "Built ${OUT_FILE} ($(du -h "${OUT_FILE}" | cut -f1))"

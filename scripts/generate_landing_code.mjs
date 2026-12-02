#!/usr/bin/env bun
// Generate docs/.vitepress/theme/components/landingCode.ts.
//
// Reads the editable Zig source in landing-snippet.zig, highlights it with
// Shiki using dual themes — Catppuccin Latte for light mode and Mocha for dark
// mode — so the block follows the site theme. VitePress's global
// `.dark .shiki span` rule switches token colors; the background switch lives
// in shiki.css.
//
// Run from the repository root: bun scripts/generate_landing_code.mjs

import { codeToHtml } from "shiki";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");
const snippetPath = path.join(
  root,
  "docs/.vitepress/theme/components/landing-snippet.zig",
);
const outPath = path.join(
  root,
  "docs/.vitepress/theme/components/landingCode.ts",
);

const code = readFileSync(snippetPath, "utf8").replace(/\n+$/, "");

// Shiki emits: <pre class="shiki shiki-themes catppuccin-latte catppuccin-mocha"
//              style="background-color:<light>;--shiki-dark-bg:<dark>;..." tabindex="0">
//              <code><span class="line">…</span>\n…</code></pre>
// defaultColor false puts both palettes on every span/prefix as CSS variables
// only — no inline colors — so VitePress's own .dark/.light span rules (and
// shiki.css for backgrounds) control both modes. Inline colors would win over
// those rules in dark mode and render dark Latte text on the dark background.
const pre = await codeToHtml(code, {
  lang: "zig",
  themes: { light: "catppuccin-latte", dark: "catppuccin-mocha" },
  defaultColor: false,
});
const openTag = pre.match(/^<pre[^>]*>/)[0];
const inner = pre
  .slice(openTag.length)
  .replace(/<\/code><\/pre>\s*$/, "")
  .replace(/^<code>/, "");

// One TS string per Zig source line, joined with real newlines so the <pre>
// renders lines the classic Shiki way (inline spans + pre whitespace).
const segments = inner.split("\n");
while (segments.length > 0 && segments.at(-1) === "") segments.pop();
for (const segment of segments) {
  if (!/^<span class="line">.*<\/span>$/.test(segment)) {
    throw new Error(`unexpected Shiki segment: ${segment.slice(0, 80)}`);
  }
}
const lines = segments.map((segment) => "  '" + segment + "'");

const output = `// Generated with: bun scripts/generate_landing_code.mjs. Do not edit by hand.
// The Zig source lives in landing-snippet.zig next to this file.

const lines = [
${lines.join(",\n")}
];

export const landingCodeHtml =
  '${openTag}<code>' +
  lines.join("\\n") +
  '</code></pre>';
`;

writeFileSync(outPath, output);
console.log(`wrote ${path.relative(root, outPath)} (${lines.length} lines)`);

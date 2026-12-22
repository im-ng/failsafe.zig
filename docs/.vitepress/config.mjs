import { defineConfig } from "vitepress";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { withMermaid } from "vitepress-plugin-mermaid";

// Docs are served from the subdomain root by default. For a legacy GitHub
// Pages project URL (/<repo>/), set DOCS_BASE to that path explicitly.
function normalizeBase(value) {
  const trimmed = String(value || "").trim();
  if (!trimmed || trimmed === "/") return "/";
  return `/${trimmed.replace(/^\/+|\/+$/g, "")}/`;
}
const base = normalizeBase(process.env.DOCS_BASE || "/");

const siteUrl = (process.env.DOCS_URL || "https://im-ng.github.io/failsafe.zig/").replace(
  /\/?$/,
  "/",
);

export default withMermaid(
  defineConfig({
    title: "failsafe.",
    description: "Resilience patterns for Zig 0.17.0",
    base,
    head: [
      ["link", { rel: "icon", href: `${base}favicon.ico` }],
      ["link", { rel: "stylesheet", href: `${base}fonts/fonts.css` }],
    ],
    markdown: {
      // Catppuccin Latte (light) and Mocha (dark). Token colors and block
      // backgrounds switch through VitePress's built-in --shiki-light and
      // --shiki-dark rules, matching the cronz docs site.
      theme: { light: "catppuccin-latte", dark: "catppuccin-mocha" },
    },
    buildEnd(siteConfig) {
      writeFileSync(
        join(siteConfig.outDir, "robots.txt"),
        `User-agent: *\nAllow: /\n\nSitemap: ${siteUrl}sitemap.xml\n`,
      );
    },
    themeConfig: {
      nav: [
        { text: "Home", link: "/" },
        { text: "Introduction", link: "/introduction" },
        { text: "Overview", link: "/overview" },
        { text: "Getting Started", link: "/started" },
        { text: "Recipes", link: "/recipes" },
      ],
      sidebar: [
        { text: "Home", link: "/" },
        { text: "Introduction", link: "/introduction" },
        { text: "Preface", link: "/preface" },
        { text: "How to read", link: "/reading-paths" },
        { text: "Getting Started", link: "/started" },
        { text: "Zig primer", link: "/zig-primer" },
        {
          text: "Guides",
          items: [
            { text: "Overview", link: "/overview" },
            { text: "Architecture", link: "/architecture" },
            { text: "Semantics reference", link: "/semantics" },
            { text: "Failure paths", link: "/failure-paths" },
            { text: "Policies", link: "/policies" },
            { text: "Recipes", link: "/recipes" },
            { text: "Cancellation & time", link: "/cancellation-and-time" },
            { text: "Testing", link: "/testing" },
            { text: "Troubleshooting", link: "/troubleshooting" },
          ],
        },
        {
          text: "Reference",
          items: [
            { text: "Parity", link: "/parity" },
            { text: "Roadmap", link: "/roadmap" },
            { text: "Attribution", link: "/attribution" },
          ],
        },
      ],
      socialLinks: [
        { icon: "github", link: "https://github.com/im-ng/failsafe.zig" },
      ],
    },
  }),
);

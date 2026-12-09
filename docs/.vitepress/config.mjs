import { defineConfig } from "vitepress";
import { withMermaid } from "vitepress-plugin-mermaid";

// Set DOCS_BASE=/failsafe-zig/ when hosting under a subpath. GitHub and Gitea Pages
// serve project sites under /<repo>/, so when DOCS_BASE is unset in CI the base is
// derived from GITHUB_REPOSITORY; plain local builds stay at "/".
const repoBase = process.env.GITHUB_REPOSITORY
  ? `/${process.env.GITHUB_REPOSITORY.split("/")[1]}/`
  : null;
const base = process.env.DOCS_BASE || repoBase || "/";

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

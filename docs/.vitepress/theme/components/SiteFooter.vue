<script setup>
import { withBase } from "vitepress/client";
</script>

<template>
  <footer class="site-foot">
    <div class="container foot-grid">
      <span class="foot-brand">failsafe<span class="dot">.</span></span>
      <span class="foot-meta">MIT · Zig 0.17.0 · built with VitePress</span>
      <span class="foot-links">
        <a href="https://github.com/im-ng/failsafe.zig" target="_blank" rel="noopener">repo</a>
        <a :href="withBase('/parity.html')">status</a>
      </span>
    </div>
  </footer>
</template>

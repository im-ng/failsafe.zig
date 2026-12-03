<script setup>
import { onMounted, watch } from "vue";
import { useRoute, useData } from "vitepress";
import DefaultTheme from "vitepress/theme";
import SiteFooter from "./components/SiteFooter.vue";

const { Layout } = DefaultTheme;
const route = useRoute();
const { site } = useData();

// Home is where route.path equals the site base, so the wordmark dot blinks
// on the index page only, matching the zero-docs theme.
const isHome = () => route.path === site.value.base || route.path === site.value.base + "index.html";
const syncHome = () => {
  if (typeof document === "undefined") return;
  document.documentElement.classList.toggle("is-home", isHome());
};
syncHome();
watch(() => route.path, syncHome);

// Color the trailing dot of the "failsafe." navbar wordmark, mirroring the
// zero-docs theme: the plain title text comes from config, and the dot is
// wrapped here so CSS can color it.
onMounted(() => {
  const el = document.querySelector(".VPNavBarTitle .title");
  const span = el && el.querySelector("span");
  if (span && span.textContent && span.textContent.endsWith(".") && !span.querySelector(".nav-dot")) {
    span.innerHTML = span.textContent.slice(0, -1) + '<span class="nav-dot">.</span>';
  }
});
</script>

<template>
  <Layout>
    <template #layout-bottom>
      <SiteFooter />
    </template>
  </Layout>
</template>

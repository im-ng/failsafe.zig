<script setup>
import { computed, onMounted, onUnmounted, ref } from "vue";
import { withBase } from "vitepress/client";
import { landingCodeHtml } from "./landingCode";

const current = ref(0);
const playing = ref(true);
const run = ref(1);
let timer;

const steps = [
  {
    lane: "call",
    label: "Fallback calls inner",
    title: "1 · Fallback wraps the call",
    detail: "Fallback does not answer yet. It calls the next policy and waits for the final result.",
    flags: "no result yet",
    trace: "fallback → call retry",
  },
  {
    lane: "call",
    label: "Retry calls inner",
    title: "2 · Retry wraps the call",
    detail: "Retry calls the breaker for every attempt. It owns the attempt counter and the delay.",
    flags: "attempts = 1",
    trace: "retry → call breaker · attempts = 1",
  },
  {
    lane: "call",
    label: "Breaker.pre checks permit",
    title: "3 · Breaker asks for a permit",
    detail: "Closed means the call goes through. Open means return ErrOpen now and skip the user function.",
    flags: "permit granted",
    trace: "breaker.pre → permit granted",
  },
  {
    lane: "call",
    label: "user fn fails",
    title: "4 · The user function fails",
    detail: "The executor records one execution. The initial result is done and success, but it carries a failure.",
    flags: "done ✓ success ✓ success_all ✓ failure = Boom",
    trace: "user fn → Fail(Boom)",
  },
  {
    lane: "result",
    label: "Breaker.post records",
    title: "5 · Breaker records the failure",
    detail: "The breaker classifies the result, fires its failure listener, and updates its stats.",
    flags: "success ✗ success_all ✗",
    trace: "breaker.post → record failure",
  },
  {
    lane: "result",
    label: "Retry decides",
    title: "6 · Retry loops",
    detail: "Retries remain. Retry marks the result not done, records it, sleeps, then calls the inner chain again.",
    flags: "done ✗ → sleep → attempts = 2",
    trace: "retry → not done → backoff → attempt 2",
  },
  {
    lane: "result",
    label: "Third attempt succeeds",
    title: "7 · The third attempt succeeds",
    detail: "The user function returns 42. Breaker records success. Retry sees success and stops the loop.",
    flags: "done ✓ success ✓ success_all ✓ value = 42",
    trace: "user fn → Ok(42) → breaker.post → retry stops",
  },
  {
    lane: "result",
    label: "Fallback passes through",
    title: "8 · Fallback returns the value",
    detail: "Fallback only runs its function on failure. Here it passes the successful result through to the executor.",
    flags: "Outcome.ok = 42",
    trace: "fallback → Outcome.ok(42)",
  },
];

const trace = computed(() => steps.slice(0, current.value + 1).map((s) => s.trace));
const active = computed(() => steps[current.value]);

function select(index) {
  current.value = index;
  playing.value = false;
  clearInterval(timer);
}

function advance() {
  if (current.value < steps.length - 1) {
    current.value += 1;
  } else {
    current.value = 0;
    run.value += 1;
  }
}

onMounted(() => {
  timer = setInterval(advance, 1400);
});

onUnmounted(() => clearInterval(timer));
</script>

<template>
  <div class="fs-home">
    <section class="hero container">
      <div class="hero-grid">
        <div class="hero-copy">
          <div class="eyebrow">Zig 0.17 · resilience patterns</div>
          <h1>When a call fails,<br /><span class="hl">the policy decides.</span></h1>
          <p class="lead">
            Wrap a function once. Retry, fallback, breakers, limiters, hedges and cache
            become values you can compose, test and explain.
          </p>
          <div class="cta">
            <a class="btn btn-accent" :href="withBase('/started')">Get started <span>→</span></a>
            <a class="btn" :href="withBase('/introduction')">Read the introduction</a>
          </div>
          <div class="band">
            <span class="band-tag">VERIFIED</span>
            <span><code>zig build test</code> · 50 tests · ReleaseSafe · cross-target</span>
          </div>
        </div>

        <div class="hero-term">
          <div class="note">one logical call</div>
          <div class="term">
            <div class="term-bar">
              <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
              <span class="term-title">attempt trace · run {{ run }}</span>
              <span class="term-status" :class="{ live: playing, paused: !playing }">
                {{ playing ? 'auto' : 'manual' }}
              </span>
            </div>
            <pre class="term-body"><span v-for="(line, i) in trace" :key="`${run}-${i}`" class="line"><span class="p">{{ '› ' }}</span>{{ line }}</span><span class="cursor">▋</span></pre>
          </div>
        </div>
      </div>
    </section>

    <section class="chain container">
      <div class="eyebrow">how a policy chain runs</div>
      <h2>Watch a call go in. Watch the result come back.</h2>
      <p class="section-lead">
        The trace above plays on its own. Click any step below to take control and read
        what that layer does. The call goes inward through blue steps, and the result
        comes back outward through orange steps.
      </p>

      <div class="chain-grid">
        <div class="lane">
          <div class="lane-title">CALL · inward</div>
          <button
            v-for="(step, i) in steps.filter((s) => s.lane === 'call')"
            :key="'c' + i"
            class="step call-step"
            :class="{ active: current === i }"
            @click="select(i)"
          >
            <span class="num">{{ i + 1 }}</span>{{ step.label }}
          </button>
        </div>

        <div class="lane">
          <div class="lane-title">RESULT · outward</div>
          <button
            v-for="(step, i) in steps.filter((s) => s.lane === 'result')"
            :key="'r' + i"
            class="step result-step"
            :class="{ active: current === i + 4 }"
            @click="select(i + 4)"
          >
            <span class="num">{{ i + 5 }}</span>{{ step.label }}
          </button>
        </div>
      </div>

      <div class="detail">
        <div>
          <h3>{{ active.title }}</h3>
          <p>{{ active.detail }}</p>
        </div>
        <code>{{ active.flags }}</code>
      </div>

      <div class="code-preview">
        <div class="code-head">
          <span class="code-file">src/main.zig</span>
          <span class="code-note">complete · copy and run</span>
        </div>
        <div v-html="landingCodeHtml"></div>
      </div>

      <p class="short-note">
        The first line is the whole composition. The list is outermost first, so
        fallback sees the final result. An open breaker takes the short path:
        <code>Breaker.pre → ErrOpen → Retry</code>. No user call, no recorded outcome.
        Blocked attempts increase <code>attempts</code> but not <code>executions</code>.
      </p>
    </section>

    <section class="cards container">
      <div class="card">
        <h3>One composition model</h3>
        <p>Every policy is a runtime value with a vtable. Order decides who sees the final result.</p>
      </div>
      <div class="card">
        <h3>Failures are values</h3>
        <p><code>Failure</code> carries a code, a cause chain, a type tag and a detail pointer.</p>
      </div>
      <div class="card">
        <h3>Time is injectable</h3>
        <p><code>RealClock</code> for production, <code>ManualClock</code> for instant tests.</p>
      </div>
      <div class="card">
        <h3>Cancellation is local</h3>
        <p>Children own cancel state. Parents keep running. Counters are shared.</p>
      </div>
    </section>

    <section class="more container">
      <div class="eyebrow">keep going</div>
      <h2>Pick the page that matches your week</h2>
      <p class="section-lead">
        Three short paths. Each one ends with material you can use in a review, not
        just a list of API names.
      </p>

      <div class="paths">
        <a class="path" :href="withBase('/started')">
          <span class="eyebrow">beginner</span>
          <h3>Write the first call</h3>
          <p>Build a runtime, add retry, run a flaky function and read the attempts.</p>
          <span class="path-meta">Getting started → Zig primer → Recipes</span>
        </a>

        <a class="path" :href="withBase('/architecture')">
          <span class="eyebrow">intermediate</span>
          <h3>Understand the machine</h3>
          <p>Open the kernel, follow one chain and learn the exact result rules.</p>
          <span class="path-meta">Architecture → Semantics → Failure paths</span>
        </a>

        <a class="path" :href="withBase('/policies')">
          <span class="eyebrow">shipping</span>
          <h3>Choose the numbers</h3>
          <p>Pick thresholds, delays and limits, then copy a complete setup.</p>
          <span class="path-meta">Policies → Recipes → Troubleshooting</span>
        </a>
      </div>

      <div class="verify">
        <div>
          <div class="eyebrow">verify locally</div>
          <h3>Three commands, no surprises</h3>
          <p>
            The same checks run in CI. The documentation examples are compiled, so
            snippets cannot quietly drift from the library.
          </p>
        </div>
        <div class="term small">
          <div class="term-bar">
            <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
            <span class="term-title">shell</span>
          </div>
          <pre class="term-body"><span class="line"><span class="p">$ </span>zig build test</span><span class="line ok">50 passed</span><span class="line"><span class="p">$ </span>zig build docs-examples</span><span class="line ok">snippets OK</span><span class="line"><span class="p">$ </span>zig build example-http-server</span><span class="line ok">final status: 200</span></pre>
        </div>
      </div>
    </section>
  </div>
</template>

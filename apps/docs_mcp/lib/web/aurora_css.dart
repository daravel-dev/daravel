/// The stylesheet of the home page (`GET /assets/aurora.css`), the
/// "Aurora" look: a dark canvas with a slowly drifting aurora behind glass
/// surfaces. Every motion waits for `prefers-reduced-motion:
/// no-preference`; phones (640 px and narrower) get neither the blur of the
/// aurora nor its drift.
const String auroraCss = r'''
:root {
  --obsidian: #040207; --ink: #0B0712; --ink-2: #120B1C; --mist: #F9F6FA;
  --indigo: #4632C9; --violet: #9965E8; --lavender: #AF98E4; --plum: #41234E;
  --terracotta: #C96B4B; --terracotta-light: #E28A69; --terracotta-deep: #9A4024;
  --fg: #F3EEF8; --fg-muted: #A79CB6; --on-mist: #1B1325; --on-mist-muted: #4A3F58;
  --control: #6F6488;
  --success: #7FD69A; --success-bg: #11301F; --warning: #F0C062; --warning-bg: #35280D;
  --danger: #FF9A96; --danger-bg: #3B1520;
  --sans: "Inter", ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
  --display: "Plus Jakarta Sans", "Inter", ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
  --mono: "Geist Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  --line: rgb(255 255 255 / .10);
  color-scheme: dark;
}
*, *::before, *::after { box-sizing: border-box; }
html { background: var(--ink); scroll-padding-top: 6rem; }
body {
  margin: 0; min-height: 100vh; color: var(--fg); background: transparent;
  font: 16px/1.6 var(--sans); -webkit-font-smoothing: antialiased;
}
[hidden] { display: none !important; }

/* Aurora canvas */
.aurora {
  position: fixed; inset: 0; z-index: -10; pointer-events: none; overflow: hidden;
  background: radial-gradient(70% 50% at 50% -12%, rgb(153 101 232 / .16), transparent 72%);
}
.blob { position: absolute; border-radius: 9999px; }
.blob-1 {
  top: -38vmax; left: -24vmax; width: 76vmax; height: 76vmax;
  background: radial-gradient(closest-side, rgb(153 101 232 / .30), rgb(153 101 232 / .09) 55%, transparent);
}
.blob-2 {
  top: 6vh; right: -42vmax; width: 86vmax; height: 86vmax;
  background: radial-gradient(closest-side, rgb(65 35 78 / .80), rgb(65 35 78 / .28) 55%, transparent);
}
.blob-3 {
  bottom: -44vmax; left: 16vw; width: 66vmax; height: 66vmax;
  background: radial-gradient(closest-side, rgb(201 107 75 / .15), transparent);
}
@media (min-width: 641px) {
  .blob { filter: blur(48px); }
}
/* Unblurred, the blobs' centres are brighter: at half opacity, muted text
   and links keep 4.5:1 inside a glass card anywhere over the canvas. */
@media (max-width: 640px) {
  .blob { opacity: .5; }
}
@media (min-width: 641px) and (prefers-reduced-motion: no-preference) {
  .blob { animation: aurora-drift 34s ease-in-out infinite alternate; will-change: transform; }
  .blob-2 { animation-duration: 43s; animation-direction: alternate-reverse; }
  .blob-3 { animation-duration: 38s; animation-delay: -14s; }
}
@keyframes aurora-drift {
  0% { transform: translate3d(0, 0, 0) scale(1); }
  50% { transform: translate3d(4vw, 3vh, 0) scale(1.06); }
  100% { transform: translate3d(-3vw, 6vh, 0) scale(.96); }
}

/* Floating pill navbar */
.nav-wrap { position: sticky; top: .75rem; z-index: 10; padding: 0 1rem; }
.nav {
  max-width: 1088px; margin: .75rem auto 0; display: flex; align-items: center; gap: 1rem;
  padding: .5rem .75rem .5rem .5rem; border-radius: 9999px; color: var(--on-mist);
  background: rgb(249 246 250 / .90);
  box-shadow: inset 0 1px 0 rgb(255 255 255 / .80), 0 0 0 1px rgb(255 255 255 / .10),
    0 12px 32px -12px rgb(4 2 7 / .90), 0 0 56px -14px rgb(153 101 232 / .60);
}
@supports ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
  .nav { -webkit-backdrop-filter: blur(16px) saturate(1.4); backdrop-filter: blur(16px) saturate(1.4); }
}
.brand { display: flex; align-items: center; gap: .625rem; color: var(--on-mist); text-decoration: none; font: 700 15px/1.2 var(--display); }
.brand:hover { text-decoration: none; }
.logo {
  width: 2.25rem; height: 2.25rem; display: grid; place-items: center; flex: none;
  border-radius: .75rem; background: var(--obsidian);
  box-shadow: 0 0 0 1px rgb(255 255 255 / .08), 0 6px 18px -6px rgb(70 50 201 / .9);
}
.logo img { width: 1.5rem; height: 1.5rem; display: block; }
.nav-links { display: flex; gap: .25rem; margin: 0 0 0 auto; padding: 0; list-style: none; }
.nav-links a {
  display: block; padding: .375rem .75rem; border-radius: 9999px; color: var(--on-mist-muted);
  font-size: 14px; font-weight: 600; text-decoration: none;
}
.nav-links a:hover { color: var(--on-mist); background: rgb(70 50 201 / .08); text-decoration: none; }
.nav a:focus-visible { outline: 2px solid var(--indigo); outline-offset: 2px; }
.version-pill {
  flex: none; font: 600 12px/1 var(--mono); color: var(--on-mist); padding: .5rem .75rem;
  border-radius: 9999px; background: rgb(70 50 201 / .10); box-shadow: inset 0 0 0 1px rgb(70 50 201 / .22);
}

/* Layout and text */
main { max-width: 1088px; margin: 0 auto; padding: 0 1.25rem 4rem; }
section { margin-top: 4.5rem; }
.hero { margin-top: 5rem; }
.eyebrow { margin: 0 0 1rem; color: var(--fg-muted); font: 600 13px/1.4 var(--mono); letter-spacing: .02em; }
h1, h2, h3 { font-family: var(--display); letter-spacing: -.015em; margin: 0; }
h1 { font-size: clamp(2.25rem, 6vw, 4rem); line-height: 1.05; max-width: 20ch; }
h2 { font-size: clamp(1.625rem, 3vw, 2rem); line-height: 1.15; margin-bottom: .5rem; }
h3 { font-size: 1.0625rem; line-height: 1.3; }
.gradient { color: var(--lavender); }
@supports ((-webkit-background-clip: text) or (background-clip: text)) {
  .gradient {
    background-image: linear-gradient(100deg, var(--lavender) 10%, var(--terracotta-light) 95%);
    -webkit-background-clip: text; background-clip: text; color: transparent;
  }
}
.lead { max-width: 40rem; margin: 1.25rem 0 0; font-size: 1.1875rem; color: var(--fg); }
.section-lead { max-width: 44rem; margin: 0 0 1.5rem; color: var(--fg-muted); }
p { margin: 0 0 .75rem; }
a { color: var(--lavender); text-decoration: none; }
a:hover { text-decoration: underline; text-underline-offset: 3px; }
a:focus-visible, button:focus-visible, input:focus-visible, select:focus-visible, pre:focus-visible {
  outline: 2px solid var(--lavender); outline-offset: 2px;
}
ul { padding-left: 1.25rem; }
li::marker { color: var(--lavender); }
.muted { color: var(--fg-muted); }
code, pre, kbd { font-family: var(--mono); font-size: .9em; }
:not(pre) > code {
  padding: .1em .4em; border-radius: .375rem; background: var(--ink-2);
  border: 1px solid var(--line); white-space: nowrap;
}
pre {
  margin: 0; padding: .875rem 1rem; overflow-x: auto; border-radius: .75rem;
  background: var(--obsidian); border: 1px solid var(--line); color: var(--fg);
  font-size: 13.5px; line-height: 1.55;
}

/* Glass cards */
.card {
  position: relative; border-radius: 1rem; padding: 1.375rem; overflow: hidden;
  background: var(--ink); border: 1px solid var(--line);
  box-shadow: 0 32px 64px -24px var(--obsidian), 0 0 80px -24px rgb(153 101 232 / .45);
}
@supports ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
  .card {
    background: linear-gradient(to bottom, rgb(255 255 255 / .04), transparent 7rem), rgb(255 255 255 / .05);
    -webkit-backdrop-filter: blur(24px); backdrop-filter: blur(24px);
  }
}
@media (max-width: 640px) {
  @supports ((backdrop-filter: blur(1px)) or (-webkit-backdrop-filter: blur(1px))) {
    .card { -webkit-backdrop-filter: blur(16px); backdrop-filter: blur(16px); }
  }
}
.card::after {
  content: ""; position: absolute; inset: 0; pointer-events: none; opacity: 0; border-radius: inherit;
  background: radial-gradient(22rem circle at var(--x, 50%) var(--y, 0%), rgb(153 101 232 / .14), transparent 60%);
}
.card > * { position: relative; z-index: 1; }
@media (hover: hover) and (prefers-reduced-motion: no-preference) {
  .card { transition: translate .2s ease, border-color .2s ease, box-shadow .2s ease; }
  .card::after { transition: opacity .2s ease; }
  .card.lift:hover {
    translate: 0 -2px; border-color: rgb(255 255 255 / .18);
    box-shadow: 0 36px 72px -24px var(--obsidian), 0 0 96px -20px rgb(153 101 232 / .55);
  }
  .card.lift:hover::after { opacity: 1; }
}
.grid { display: grid; gap: 1rem; grid-template-columns: repeat(auto-fit, minmax(16rem, 1fr)); }
.card h3 { margin-bottom: .5rem; }
.card p:last-child { margin-bottom: 0; }
.card pre + p, .card p + pre { margin-top: .75rem; }

/* Endpoint */
.endpoint { margin-top: 2rem; display: flex; align-items: center; gap: .75rem 1rem; flex-wrap: wrap; max-width: 44rem; }
.endpoint .label { color: var(--fg-muted); font: 600 12px/1 var(--mono); text-transform: uppercase; letter-spacing: .08em; }
.endpoint code#endpoint {
  flex: 1 1 16rem; min-width: 0; padding: 0; border: 0; background: none; white-space: normal;
  overflow-wrap: anywhere; font-size: 1.0625rem; color: var(--fg);
}
.card-head { display: flex; align-items: center; justify-content: space-between; gap: .75rem; margin-bottom: .5rem; }
.card-head h3 { margin: 0; }
pre.cmd { white-space: pre-wrap; overflow-wrap: anywhere; }

/* Buttons and fields */
.btn {
  appearance: none; display: inline-flex; align-items: center; justify-content: center; gap: .375rem;
  padding: .625rem 1rem; border-radius: .75rem; border: 1px solid transparent; cursor: pointer;
  font: 600 14px/1.2 var(--sans); color: var(--fg); background: var(--indigo);
  box-shadow: 0 8px 24px -10px rgb(70 50 201 / .9);
}
.btn.small { padding: .375rem .75rem; font-size: 13px; }
.btn.secondary { background: rgb(255 255 255 / .06); border-color: var(--line); box-shadow: none; }
.btn:disabled { opacity: .6; cursor: progress; }
@media (hover: hover) and (prefers-reduced-motion: no-preference) {
  .btn { transition: translate .2s ease, background-color .2s ease, border-color .2s ease; }
  .btn:hover:not(:disabled) { translate: 0 -1px; }
}
.btn.secondary:hover { border-color: rgb(255 255 255 / .2); }
.field {
  appearance: none; min-width: 0; padding: .625rem .875rem; border-radius: .75rem;
  border: 1px solid var(--control); background: var(--obsidian); color: var(--fg);
  font: 15px/1.3 var(--sans);
}
.field::placeholder { color: var(--fg-muted); opacity: 1; }
select.field { padding-right: 2rem; background-image: linear-gradient(45deg, transparent 50%, var(--fg-muted) 50%), linear-gradient(135deg, var(--fg-muted) 50%, transparent 50%); background-position: calc(100% - 1rem) 55%, calc(100% - .7rem) 55%; background-size: .3rem .3rem; background-repeat: no-repeat; }

/* Tools and limits */
.prim { list-style: none; margin: 0; padding: 0; display: grid; gap: .75rem; }
.prim li { display: grid; gap: .125rem; }
.prim code { justify-self: start; color: var(--lavender); }
.facts { margin: 0; display: grid; gap: .875rem; }
.facts div { display: grid; grid-template-columns: minmax(8rem, 12rem) 1fr; gap: 1rem; }
.facts dt { color: var(--fg-muted); }
.facts dd { margin: 0; }

/* Try a search */
.search { display: flex; flex-wrap: wrap; gap: .5rem; }
.search .field[type="search"] { flex: 1 1 16rem; }
.status { min-height: 1.6em; margin: 1rem 0 0; color: var(--fg-muted); }
.status.error { color: var(--danger); }
.results { list-style: none; margin: 1rem 0 0; padding: 0; display: grid; gap: .75rem; }
.result .page { margin: 0 0 .25rem; font: 600 12.5px/1.4 var(--mono); color: var(--lavender); }
.result h3 { margin-bottom: .625rem; }
.result pre { white-space: pre-wrap; overflow-wrap: anywhere; max-height: 16rem; overflow-y: auto; font-size: 13px; }
.result .missing { margin: .625rem 0 0; font-size: 14px; color: var(--warning); }
.nojs { color: var(--fg-muted); }
.js .nojs { display: none; }

@media (prefers-reduced-motion: no-preference) {
  .results .result { animation: enter .22s cubic-bezier(.2, .8, .2, 1) both; }
  .status { animation: fade .22s ease both; }
}
@keyframes enter { from { opacity: 0; transform: scale(.96) translate(0, .5rem); } }
@keyframes fade { from { opacity: 0; } }

footer { max-width: 1088px; margin: 0 auto; padding: 2rem 1.25rem 3rem; color: var(--fg-muted); font-size: 14px; border-top: 1px solid var(--line); }
footer p { margin: 0 0 .375rem; }

@media (max-width: 760px) {
  .nav-links { display: none; }
  .version-pill { margin-left: auto; }
}
@media (max-width: 640px) {
  .hero { margin-top: 3rem; }
  section { margin-top: 3.25rem; }
  .facts div { grid-template-columns: 1fr; gap: .125rem; }
  .card { padding: 1.125rem; }
}
''';

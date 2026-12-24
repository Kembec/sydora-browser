// Runs src/cosmetic.js in a real page, in an isolated world, as the engine
// does. Needs Node 22+ and a Chromium-based browser (headless, its own
// throwaway profile):
//
//   SYDORA_CHROME=/path/to/chrome node sydora/privacy-ffi/tests/cosmetic_page.mjs
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";

const CHROME = process.env.SYDORA_CHROME;
if (!CHROME) throw new Error("set SYDORA_CHROME to a Chromium-based browser");
const SCRIPT = await readFile(new URL("../src/cosmetic.js", import.meta.url), "utf8");

const PAGE = `<!doctype html><title>Test page</title>
<div id="known" class="ad-slot">ad</div>
<div id="generic" class="banner-ad">ad</div>
<div id="styled" class="ok-box">box</div>
<section id="card"><p><span id="label">Sponsored</span></p></section>
<section id="story"><p><span>A story</span></p></section>
<div id="wrap"><i id="inner" data-kind="promo-7">x</i></div><b id="after">y</b>
<ul><li id="first">one</li><li id="second">two</li></ul>
<div id="gone">x</div><div id="attr" onclick="x()" class="keep drop">x</div>
<div id="path">x</div><div id="xpath">Promoted</div><strong id="css">x</strong>
<article><u id="child">Promo</u></article><div id="content">text</div>`;

const server = createServer((_, response) => {
  // The strictest page there is: no inline style or script.
  response.setHeader("content-security-policy", "default-src 'none'; style-src 'none'");
  response.setHeader("content-type", "text/html");
  response.end(PAGE);
}).listen(0, "127.0.0.1");
await new Promise((done) => server.once("listening", done));

const profile = await mkdtemp(join(tmpdir(), "sydora-cosmetic-"));
const chrome = spawn(CHROME, [
  "--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`,
  "--no-first-run", "--disable-background-networking", "--use-mock-keychain", "about:blank",
]);
const failsafe = setTimeout(() => chrome.kill(), 45_000);

try {
  const endpoint = await new Promise((done, fail) => {
    let log = "";
    chrome.stderr.on("data", (chunk) => {
      log += chunk;
      const found = /DevTools listening on (ws:\S+)/.exec(log);
      if (found) done(found[1]);
    });
    chrome.once("exit", () => fail(new Error(`the browser ended:\n${log}`)));
  });
  const socket = new WebSocket(endpoint);
  await new Promise((done) => socket.addEventListener("open", done));
  let last = 0;
  const waiting = new Map();
  const listeners = new Map();
  socket.addEventListener("message", ({ data }) => {
    const message = JSON.parse(data);
    if (message.id) waiting.get(message.id)(message);
    else listeners.get(message.method)?.(message.params);
  });
  let sessionId;
  const send = async (method, params = {}) => {
    const id = ++last;
    const answer = await new Promise((done) => {
      waiting.set(id, done);
      socket.send(JSON.stringify({ id, method, params, sessionId }));
    });
    if (answer.error) throw new Error(`${method}: ${answer.error.message}`);
    return answer.result;
  };
  const { targetId } = await send("Target.createTarget", { url: "about:blank" });
  ({ sessionId } = await send("Target.attachToTarget", { targetId, flatten: true }));
  await send("Page.enable");
  const loaded = new Promise((done) => listeners.set("Page.loadEventFired", done));
  const { frameId } = await send("Page.navigate", { url: `http://127.0.0.1:${server.address().port}/story?x=1` });
  await loaded;
  const { executionContextId } = await send("Page.createIsolatedWorld", { frameId });

  const evaluate = async (expression, contextId) => {
    const { result, exceptionDetails } = await send("Runtime.evaluate", { expression, contextId, returnByValue: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  };
  const inWorld = (expression) => evaluate(expression, executionContextId);
  const inPage = (expression) => evaluate(expression);
  const report = () => inWorld("globalThis.__sydoraCosmetic?.report() ?? null");
  const shown = (id) => inPage(`getComputedStyle(document.getElementById("${id}")).display !== "none"`);
  const css = (arg) => ({ type: "css-selector", arg });

  assert.equal(await report(), null, "nothing before the filter's script");
  const data = {
    hide: [".ad-slot", "[[not a selector", 'x{background:red} y'],
    generic: true,
    procedural: [
      { selector: [css(".ok-box")], action: { type: "style", arg: "opacity: 0.5" } },
      { selector: [css("section"), { type: "has-text", arg: "/^\\s*sponsored/i" }] },
      { selector: [css("i"), { type: "matches-attr", arg: '"data-kind"="/^promo-\\d+$/"' }, { type: "upward", arg: "1" }] },
      { selector: [css("#first"), css("+ li")] },
      { selector: [css("#gone")], action: { type: "remove" } },
      { selector: [css("#attr")], action: { type: "remove-attr", arg: "onclick" } },
      { selector: [css("#attr")], action: { type: "remove-class", arg: "drop" } },
      { selector: [css("#path"), { type: "matches-path", arg: "/story" }] },
      { selector: [{ type: "xpath", arg: '//div[text()="Promoted"]' }] },
      { selector: [css("strong"), { type: "matches-css", arg: "font-weight: 700" }] },
      { selector: [css("div"), { type: "an-operator-of-tomorrow", arg: "" }] },
      { selector: [css("div"), { type: "has-text", arg: "/(/" }] },
      { selector: [css("article > "), { type: "has-text", arg: "Promo" }] },
      { selector: [{ type: "has-text", arg: "story" }] },
      { selector: [css("body")], action: { type: "remove" } },
    ],
  };
  await inWorld(`(${SCRIPT})(${JSON.stringify(data)});`);

  assert.equal(await shown("known"), false, "a site's own selector hides, whatever the page's CSP");
  assert.equal(await shown("generic"), true);
  const first = await report();
  assert.ok(first.classes.includes("banner-ad") && first.ids.includes("content"), JSON.stringify(first));
  for (const id of ["card", "wrap", "second", "path", "xpath", "css", "child"]) assert.equal(await shown(id), false, id);
  for (const id of ["story", "after", "first", "content", "attr"]) assert.equal(await shown(id), true, id);
  assert.equal(await inPage(`getComputedStyle(document.getElementById("styled")).opacity`), "0.5");
  assert.equal(await inPage(`document.getElementById("gone")`), null);
  assert.deepEqual(await inPage(`[document.getElementById("attr").hasAttribute("onclick"), document.getElementById("attr").className]`), [false, "keep"]);

  await inWorld(`globalThis.__sydoraCosmetic?.hide([".banner-ad"]);`);
  assert.equal(await shown("generic"), false, "the answer to a report hides");
  assert.equal(await report(), null, "nothing new, nothing reported");

  await inPage(`document.body.insertAdjacentHTML("beforeend",
    '<div id="late" class="ad-slot"><em class="late-name">x</em></div><section id="late-card">Sponsored</section>');
    document.getElementById("content").classList.add("changed-name");`);
  assert.deepEqual((await report()).classes.sort(), ["changed-name", "late-name"]);
  assert.equal(await shown("late"), false);
  assert.equal(await shown("late-card"), false, "procedural rules see new elements");

  assert.equal(await inPage("typeof globalThis.__sydoraCosmetic"), "undefined", "the page can't see it");
  await inPage("document.adoptedStyleSheets = []");
  assert.equal(await shown("known"), true);
  await report();
  assert.equal(await shown("known"), false, "a page that drops the sheet gets it back");

  await inPage(`document.body.insertAdjacentHTML("beforeend", Array.from({ length: 9000 }, (_, i) => '<p class="many-' + i + '"></p>').join(""))`);
  const counts = [];
  for (let next = await report(); next; next = await report()) counts.push(next.classes.length);
  assert.deepEqual(counts, [4000, 4000, 1000], "a big page is reported in parts");

  await inPage(`document.body.insertAdjacentHTML("beforeend", Array.from({ length: 1000 }, (_, i) => '<p class="' + "\u4e00".repeat(190) + i + '"></p>').join(""))`);
  let long = 0;
  for (let next = await report(); next; next = await report()) {
    assert.ok(JSON.stringify(next).length * 6 < 512 * 1024, "a report stays below the engine's limit");
    long += next.classes.length;
  }
  assert.equal(long, 1000, "and nothing is lost");
  assert.equal(await inPage(`getComputedStyle(document.body).display`), "block", "no rule hides the whole page");
  console.log("cosmetic_page: ok");
} finally {
  clearTimeout(failsafe);
  const ended = new Promise((done) => chrome.once("exit", done));
  chrome.kill();
  await ended;
  server.close();
  await rm(profile, { recursive: true, force: true, maxRetries: 5 });
}
process.exit(0);

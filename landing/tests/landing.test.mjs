import { JSDOM, VirtualConsole } from "jsdom";
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createHash } from "node:crypto";

const site = fileURLToPath(new URL("..", import.meta.url)).replace(/[\\/]$/, "");
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const expected = {
  "먼저 읽어주세요.txt": "21a277c85758d6cc31277bec2c6a5b7d7a81ee11839112bb720c50b697ccb929",
  "압축 파일.svg": "4268779d6a5630b2af1228a0f438aa1e98dd7f29e7dc4d218b8d78f927e68e06",
  "앱 아이콘.svg": "58a0e8f0a5d18223527eb5d04b1728309b2fa1b49d76d4f168080192219e73b3",
  "파우치.webp": "bc8e6d32fb329aeb3fd3edbb7de592ec4032bc3cf739dff1392450458e418fa3",
};
const html = readFileSync(site + "/index.html", "utf8");
const code = readFileSync(site + "/main.js", "utf8");
const data = readFileSync(site + "/assets/binzip-sample.zip");
const local = readFileSync(site + "/assets/sample-local.js", "utf8");
const cases = [
  ["Win32", "Win", 0, "win"],
  ["Win32", "Windows NT 10.0; x86)", 0, null],
  ["MacIntel", "Mac", 0, "mac"],
  ["Linux x86_64", "X11 Linux x86_64", 0, "linux"],
  ["Linux armv8", "Android Mobile", 1, null],
  ["MacIntel", "Safari", 5, null],
  ["Linux aarch64", "Linux aarch64", 0, null],
  ["Linux x86_64", "CrOS x86_64", 1, null],
];
// Exercise download bytes and ZIP decoding with native streams. Model just the
// browser UI primitives (dialog, canvas, media settings, file and HTTP loading).
const configs = [];
const boot = ({
  platform = "Win32",
  ua = "Win",
  touch = 0,
  file = false,
  corrupt = false,
  reduce = false,
  saveData = false,
  noAPI = false,
  slow = false,
} = {}) => {
  const errors = [];
  const logs = new VirtualConsole();
  logs.on("jsdomError", (e) => errors.push(String(e)));
  const dom = new JSDOM(html, {
    runScripts: "outside-only",
    pretendToBeVisual: true,
    virtualConsole: logs,
    url: file ? pathToFileURL(site + "/index.html").href : "http://localhost/root/",
  });
  const win = dom.window;
  const doc = win.document;
  const q = (s) => doc.querySelector(s),
    all = (s) => [...doc.querySelectorAll(s)];
  const browser = {
    dom,
    win,
    doc,
    q,
    all,
    errors,
    corrupt,
    frames: [],
    downloads: [],
    assets: [],
    requests: [],
  };
  configs.push(browser);
  for (const [key, value] of Object.entries({
    platform,
    userAgent: ua,
    maxTouchPoints: touch,
    connection: { saveData },
  })) {
    Object.defineProperty(win.navigator, key, { value });
  }
  Object.assign(win, {
    Blob,
    Response,
    TextDecoder,
    DecompressionStream: noAPI ? undefined : DecompressionStream,
  });
  win.matchMedia = (query) => ({
    matches: query.includes("reduce") && reduce,
    addEventListener: () => {},
  });
  win.HTMLDialogElement.prototype.showModal = function () {
    this.open = true;
    this.querySelector("button").focus();
  };
  win.HTMLDialogElement.prototype.close = function () {
    this.open = false;
    this.dispatchEvent(new win.Event("close"));
  };
  win.HTMLCanvasElement.prototype.getContext = () => ({
    drawImage(img) {
      browser.frames.push(img.src);
    },
    clearRect() {},
  });
  win.HTMLImageElement.prototype.decode = async function () {
    browser.assets.push(this.src);
    assert.ok(readFileSync(site + this.src.slice(this.src.indexOf("/assets/"))).length > 300);
    if (slow) throw new Error("missing motion frames");
  };
  win.fetch = async (path) => {
    browser.requests.push(path);
    assert.equal(path, "assets/binzip-sample.zip");
    const bytes = Buffer.from(data);
    if (browser.corrupt === 1) bytes[176] ^= 0x08;
    if (browser.corrupt === 2) bytes[2] = 0x40;
    if (browser.corrupt === 3) bytes[32] ^= 0x40;
    if (browser.corrupt === 4) return new Response("", { status: 503 });
    if (browser.corrupt === 5) bytes[bytes.length - 22] = 0x40;
    return new Response(bytes);
  };
  const parent = doc.head;
  const append = parent.append.bind(parent);
  parent.append = (node) => {
    append(node);
    if (node.src?.endsWith("sample-local.js")) {
      win.eval(local);
      node.onload();
    }
  };
  const blobs = new Map();
  win.URL.createObjectURL = (blob) => {
    const url = "blob:example/" + (blobs.size + 1);
    blobs.set(url, blob);
    return url;
  };
  win.URL.revokeObjectURL = (url) => blobs.delete(url);
  win.HTMLAnchorElement.prototype.click = function () {
    browser.downloads.push({
      name: this.download,
      blob: blobs.get(this.href),
      href: this.href,
    });
  };
  win.eval(code);
  return browser;
};
const tick = () => new Promise((resolve) => setImmediate(resolve));
async function until(test) {
  const end = Date.now() + 4000;
  while (!test()) {
    if (Date.now() > end) assert.fail("condition timeout");
    await tick();
  }
}
async function action(b, id) {
  b.q("#" + id).click();
  await until(() => b.q(".toolbar").getAttribute("aria-busy") === "false");
}

for (const [platform, ua, touch, os] of cases)
  test("Platform " + platform + " " + ua, () => {
    const b = boot({ platform, ua, touch });
    const btn = b.q("#primary");
    assert.equal(
      btn.getAttribute("href"),
      os ? b.q("[data-build=" + os + "]").getAttribute("href") : "#download",
    );
    assert.equal(btn.hasAttribute("download"), !!os);
    for (const key of ["linux", "mac", "win"]) {
      b.q("#choose").click();
      assert.equal(b.q("#platforms").hidden, false);
      b.q("[data-os=" + key + "]").click();
      assert.equal(b.q("#platforms").hidden, true);
      assert.ok(b.q("[data-build=" + key + "]").classList.contains("recommended"));
      assert.equal(btn.href, b.q("[data-build=" + key + "]").href);
      assert.equal(b.doc.activeElement, btn);
      assert.equal(
        b.q("#primary-info").textContent,
        b.q("[data-build=" + key + "]").dataset.note,
      );
    }
  });

test("Project links in navigation, downloads and footer", () => {
  const b = boot({});
  for (const section of [".menu", "#download", "footer"]) {
    const links = b.all(section + ' a[href^="https://github.com/"]');
    assert.equal(links.length, 1);
    assert.equal(links[0].href, "https://github.com/sioaeko/Binzip");
    assert.match(links[0].textContent, /GitHub/);
    assert.equal(links[0].target, "_blank");
    assert.ok(links[0].relList.contains("noopener"));
  }
});

test("Navigation, focus, dismissal", () => {
  const b = boot({});
  const key = (target, k) =>
    b.q(target).dispatchEvent(new b.win.KeyboardEvent("keydown", { key: k, bubbles: true }));
  b.q(".nav-toggle").click();
  assert.equal(b.q(".nav-toggle").getAttribute("aria-expanded"), "true");
  assert.equal(b.doc.activeElement, b.q(".menu a"));
  key(".menu a", "Escape");
  assert.equal(b.doc.activeElement, b.q(".nav-toggle"));
  assert.equal(b.q(".nav-toggle").getAttribute("aria-expanded"), "false");
  key("#choose", "ArrowDown");
  assert.equal(b.doc.activeElement, b.q("[data-os=win]"));
  key("[data-os=win]", "ArrowDown");
  assert.equal(b.doc.activeElement, b.q("[data-os=mac]"));
  key("[data-os=mac]", "Escape");
  assert.equal(b.doc.activeElement, b.q("#choose"));
  assert.ok(b.q("#platforms").hidden);
  b.q("#choose").click();
  b.q("h1").click();
  assert.ok(b.q("#platforms").hidden);
});

test("Format interactions", () => {
  const b = boot({});
  for (const item of b.all(".format")) {
    item.click();
    assert.equal(b.q("#format-detail").hidden, false);
    assert.equal(b.q("#format-detail span").textContent, item.dataset.detail);
    assert.equal(b.all(".format[aria-expanded=true]").length, 1);
  }
  b.q(".format:last-child").click();
  assert.ok(b.q("#format-detail").hidden);
  b.q("#format-more").click();
  assert.ok(!b.q("#format-details").hidden);
  b.q("#format-more").click();
  assert.ok(b.q("#format-details").hidden);
});

test("R3 and R4 measurements", () => {
  const b = boot({});
  // verify.py compares the source numbers against the full benchmark in the release ZIP.
  const results = {
    gui: ["2.701초", "1.277초", "2.11배"],
    windows: ["2.223초", "1.064초", "2.09배"],
    mac: ["3.265초", "1.967초", "1.66배"],
  };
  for (const item of b.all("[data-engine]")) {
    item.click();
    const [before, after, ratio] = results[item.dataset.engine];
    assert.equal(b.q(".old b").textContent, before);
    assert.equal(b.q(".new b").textContent, after);
    assert.equal(b.q("#ratio").textContent, ratio);
    assert.equal(b.all("[data-engine][aria-pressed=true]").length, 1);
  }
});

for (const file of [true, false])
  test("Real sample previews & all 4 extracted bytes. file://=" + file, async () => {
    const b = boot({ file });
    for (const item of b.all("input[name=member]")) {
      item.click();
      const name = item.nextElementSibling.textContent;
      await action(b, "inspect");
      assert.equal(b.q("#viewer").open, true);
      assert.equal(b.q("#preview-name").textContent, name);
      if (name.endsWith(".txt"))
        assert.equal(digest(b.q("#viewer pre").textContent), expected[name]);
      else assert.equal(b.q("#viewer img").alt, name);
      b.q("#viewer").close();
      await action(b, "extract");
      const saved = b.downloads.at(-1);
      assert.equal(saved.name, name);
      assert.equal(digest(Buffer.from(await saved.blob.arrayBuffer())), expected[name]);
    }
    await action(b, "check");
    assert.equal(b.q(".archive-status").dataset.kind, "success");
    assert.equal(b.requests.length, file ? 0 : 1);
    assert.equal(b.downloads.length, 4);
  });

for (const problem of [1, 2, 3, 4, 5])
  test("Error, no output and retry for broken example " + problem, async () => {
    const b = boot({ corrupt: problem });
    await action(b, "extract");
    assert.equal(b.q(".archive-status").dataset.kind, "error");
    assert.equal(b.downloads.length, 0);
    assert.equal(b.q(".files").disabled, false);
    b.corrupt = false;
    await action(b, "check");
    assert.equal(b.q(".archive-status").dataset.kind, "success");
    assert.equal(b.requests.length, 2);
  });

test("Unsupported browser can still get ZIP", () => {
  const b = boot({ noAPI: true });
  assert.equal(b.q(".files").disabled, true);
  assert.equal(
    b.q(".feature-copy .text-action").getAttribute("href"),
    "assets/binzip-sample.zip",
  );
});

for (const mode of ["reduce", "saveData"])
  test("No animation frames with " + mode, () => {
    const b = boot({ [mode]: true });
    const pocket = b.q(".pocket");
    pocket.click();
    assert.match(b.q(".pocket-still").src, /closed.webp$/);
    assert.equal(b.assets.length, 0);
    pocket.click();
    assert.match(b.q(".pocket-still").src, /open.webp$/);
  });

test("Pouch under rapid input, missing frames, reverse", async () => {
  const b = boot({});
  const button = b.q(".pocket");
  button.click();
  await until(() => b.frames.length >= 4);
  button.click();
  await until(() => b.frames.length > 4 && b.q("canvas").hidden);
  assert.equal(button.getAttribute("aria-pressed"), "false");
  assert.match(b.q(".pocket-still").src, /open.webp$/);
  button.click();
  await until(() => b.q(".pocket-still").src.endsWith("closed.webp") && b.q("canvas").hidden);
  assert.ok(b.frames.length > 15);
  assert.equal(b.assets.length, 25);
  const other = boot({ slow: true });
  other.q(".pocket").click();
  await until(() => other.q(".pocket-still").src.endsWith("closed.webp"));
  assert.equal(other.q("canvas").hidden, true);
});

test("Concurrent clicks do not extract twice", async () => {
  const b = boot({});
  b.q("#extract").click();
  b.q("#extract").click();
  b.q("#check").click();
  await until(() => b.q(".toolbar").getAttribute("aria-busy") === "false");
  assert.equal(b.downloads.length, 1);
  assert.equal(b.requests.length, 1);
});

test("A suspended frame clock finishes on the wall clock", async () => {
  const b = boot({});
  b.win.requestAnimationFrame = () => 42;
  const button = b.q(".pocket");
  button.click();
  await until(() => b.q(".pocket-still").src.endsWith("closed.webp"));
  assert.equal(button.hasAttribute("aria-busy"), false);
  assert.equal(b.q("canvas").hidden, true);
});

test("Menu flips when the space under the button is short", () => {
  const b = boot({});
  Object.defineProperty(b.q("#platforms"), "scrollHeight", { value: 208 });
  b.q(".get-button").getBoundingClientRect = () => ({ top: 528, bottom: 589 });
  b.q("#choose").click();
  assert.ok(b.q("#platforms").classList.contains("opens-up"));
  b.win.innerHeight = 999;
  b.win.dispatchEvent(new b.win.Event("resize"));
  assert.ok(!b.q("#platforms").classList.contains("opens-up"));
});

test("No initial file requests or preloaded animation frames", () => {
  const b = boot();
  assert.deepEqual(b.requests, []);
  assert.deepEqual(b.assets, []);
  assert.deepEqual(b.downloads, []);
});

test("No DOM exceptions", () => {
  const errors = [];
  for (const b of configs) {
    errors.push(...b.errors);
    b.win.close();
  }
  assert.deepEqual(errors, []);
});

(() => {
  "use strict";

  const get = (selector, root = document) => root.querySelector(selector);
  const all = (selector, root = document) => [...root.querySelectorAll(selector)];

  function setupNavigation() {
    const header = get(".mast");
    const menu = get(".menu");
    const button = get(".nav-toggle");
    const narrow = matchMedia("(max-width: 860px)");

    function setOpen(open) {
      if (header.classList.contains("is-open") === open) return;
      header.classList.toggle("is-open", open);
      button.setAttribute("aria-expanded", String(open));
      button.setAttribute("aria-label", open ? "메뉴 닫기" : "메뉴 열기");
    }

    button.hidden = false;
    button.addEventListener("click", () => {
      const open = !header.classList.contains("is-open");
      setOpen(open);
      if (open) get("a", menu).focus({ preventScroll: true });
    });
    header.addEventListener("keydown", event => {
      if (event.key === "Escape" && header.classList.contains("is-open")) {
        setOpen(false);
        button.focus();
      }
    });
    document.addEventListener("click", event => {
      if (!button.contains(event.target)) setOpen(false);
    });
    document.addEventListener("focusin", event => {
      if (!header.contains(event.target)) setOpen(false);
    });
    narrow.addEventListener("change", () => setOpen(false));
  }

  function currentPlatform() {
    const platform = navigator.userAgentData?.platform || navigator.platform;
    const ua = navigator.userAgent;
    if (/Android|CrOS|iPhone|iPad|iPod|Mobile/i.test(ua) ||
        (/Mac/i.test(platform) && navigator.maxTouchPoints > 1)) return null;
    if (/^Win/i.test(platform) && !/Windows NT [^;]+; (?:x86|IA32)[;)]/i.test(ua)) return "win";
    if (/^Mac/i.test(platform)) return "mac";
    if (/^Linux/i.test(platform) && /x86_64|amd64/i.test(ua)) return "linux";
    return null;
  }

  function setupDownloads() {
    const control = get(".get-button");
    const primary = get("#primary");
    const choose = get("#choose");
    const popup = get("#platforms");
    const choices = all("[data-os]", popup);
    const builds = all("[data-build]");
    const names = { win: "Windows", mac: "macOS", linux: "Linux" };

    function placePopup() {
      const bounds = control.getBoundingClientRect();
      const above = bounds.top - 22;
      const below = window.innerHeight - bounds.bottom - 22;
      const opensUp = below < popup.scrollHeight && above > below;
      popup.classList.toggle("opens-up", opensUp);
      popup.style.maxHeight = Math.max(86, opensUp ? above : below) + "px";
    }

    function selectPlatform(os) {
      const link = builds.find(build => build.dataset.build === os);
      if (!link) return;
      for (const button of choices) {
        button.setAttribute("aria-pressed", String(button.dataset.os === os));
      }
      for (const build of builds) build.classList.toggle("recommended", build === link);
      primary.href = link.getAttribute("href");
      primary.download = "";
      get("use", primary).setAttribute("href", "#" + os);
      get("span", primary).textContent = names[os] + "용 다운로드";
      get("#primary-info").textContent = link.dataset.note;
      get("#all-downloads").hidden = false;
    }

    function setOpen(open) {
      if (popup.hidden === !open) return;
      popup.hidden = !open;
      choose.setAttribute("aria-expanded", String(open));
      if (open) {
        placePopup();
        window.addEventListener("resize", placePopup);
      } else {
        window.removeEventListener("resize", placePopup);
      }
    }

    choose.hidden = false;
    selectPlatform(currentPlatform());
    choose.addEventListener("click", () => setOpen(popup.hidden));
    choices.forEach(button => {
      button.addEventListener("click", () => {
        selectPlatform(button.dataset.os);
        setOpen(false);
        primary.focus({ preventScroll: true });
      });
    });
    control.addEventListener("keydown", event => {
      if (event.key === "Escape" && !popup.hidden) {
        setOpen(false);
        choose.focus();
      } else if (["ArrowDown", "ArrowUp"].includes(event.key) && event.target !== primary) {
        event.preventDefault();
        setOpen(true);
        const items = all("button, a", popup);
        const index = items.indexOf(event.target);
        const next = event.key === "ArrowDown" ? index + 1 : (index < 0 ? -1 : index - 1);
        items[(next + items.length) % items.length].focus();
      }
    });
    document.addEventListener("click", event => {
      if (!choose.contains(event.target)) setOpen(false);
    });
    document.addEventListener("focusin", event => {
      if (!control.contains(event.target)) setOpen(false);
    });
  }

  function setupPouch() {
    const button = get(".pocket");
    const still = get(".pocket-still", button);
    const small = get("source", button);
    const canvas = get("canvas", button);
    const context = canvas.getContext("2d");
    const reduced = matchMedia("(prefers-reduced-motion: reduce)");
    const hint = get(".hint span", button);
    const last = 26;
    const duration = 820;
    let target = 0;
    let position = 0;
    let frames;
    let loading = false;
    let request = 0;
    let previous = 0;
    let finishTimer;

    function switchImage() {
      const state = target === last ? "closed" : "open";
      const path = "assets/pouch-" + state;
      small.srcset = path + "-sm.webp";
      still.src = path + ".webp";
      still.alt = target ? "지퍼를 닫은 파란색 Binzip 파우치" : "사진과 문서, 음악 파일이 든 파란색 Binzip 파우치";
    }

    function setStill() {
      switchImage();
      position = target;
      canvas.hidden = true;
      button.classList.remove("pocket-state");
      button.removeAttribute("aria-busy");
      cancelAnimationFrame(request);
      clearTimeout(finishTimer);
      request = 0;
    }

    function startClock() {
      previous = performance.now();
      // A background window may suspend rendering even when the tab is visible.
      clearTimeout(finishTimer);
      finishTimer = setTimeout(setStill, Math.abs(target - position) * duration / last + 80);
    }

    function draw() {
      const now = performance.now();
      const step = (now - previous) * last / duration;
      previous = now;
      position += Math.sign(target - position) * Math.min(step, Math.abs(target - position));
      if (position === target || document.hidden || reduced.matches) {
        setStill();
        return;
      }
      const frame = Math.max(1, Math.min(last - 1, Math.round(position)));
      context.clearRect(0, 0, canvas.width, canvas.height);
      context.drawImage(frames[frame - 1], 0, 0, canvas.width, canvas.height);
      // Start decoding the final pose behind the first frame.
      if (canvas.hidden) switchImage();
      button.classList.add("pocket-state");
      canvas.hidden = false;
      request = requestAnimationFrame(draw);
    }

    async function transition() {
      if (!context || reduced.matches || navigator.connection?.saveData) {
        setStill();
        return;
      }
      if (request) {
        switchImage();
        startClock();
        return;
      }
      if (loading) return;
      if (!frames) {
        loading = true;
        button.setAttribute("aria-busy", "true");
        // Fetch the motion sequence on demand. Slow requests fall back to stills.
        const images = Array.from({ length: last - 1 }, (_, index) => {
          const frame = new Image();
          frame.src = "assets/frames/" + String(index + 1).padStart(2, "0") + ".webp";
          return frame;
        });
        let timer;
        const timeout = new Promise(resolve => { timer = setTimeout(() => resolve(false), 1100); });
        const ready = Promise.all(images.map(image => image.decode())).then(() => {
          frames = images;
          return true;
        }).catch(() => false);
        const play = await Promise.race([ready, timeout]);
        clearTimeout(timer);
        loading = false;
        if (!play || position === target || reduced.matches || document.hidden) {
          setStill();
          return;
        }
      }
      startClock();
      request = requestAnimationFrame(draw);
    }

    button.disabled = false;
    button.addEventListener("click", () => {
      target = last - target;
      hint.textContent = target ? "눌러서 풀기!" : "눌러서 압축!";
      button.setAttribute("aria-pressed", String(target === last));
      transition();
    });
    document.addEventListener("visibilitychange", () => {
      if (document.hidden && request) setStill();
    });
  }

  function setupFormats() {
    const buttons = all(".format");
    const detail = get("#format-detail");
    const more = get("#format-more");
    const list = get("#format-details");
    list.hidden = true;
    more.hidden = false;
    more.addEventListener("click", () => {
      list.hidden = !list.hidden;
      more.setAttribute("aria-expanded", String(!list.hidden));
      more.firstChild.textContent = list.hidden ? "전체 형식 보기 " : "전체 형식 접기 ";
    });
    for (const item of buttons) {
      item.disabled = false;
      item.addEventListener("click", () => {
        const expand = item.getAttribute("aria-expanded") !== "true";
        for (const button of buttons) {
          button.setAttribute("aria-expanded", String(expand && item === button));
        }
        detail.hidden = !expand;
        if (expand) {
          get("strong", detail).textContent = item.dataset.format + " · " + item.dataset.action;
          get("span", detail).textContent = item.dataset.detail;
        }
      });
    }
  }

  function setupBenchmarks() {
    // Medians for zip-tree:file in benchmarks-zip-r3-r4.json, in seconds.
    const results = {
      gui:     ["Windows 앱 엔진", 2.700603, 1.276936],
      windows: ["Windows CLI", 2.223186, 1.063648],
      mac:     ["Mac M4", 3.265018, 1.966530]
    };
    const buttons = all("[data-engine]");
    get(".switch").hidden = false;
    for (const item of buttons) {
      item.addEventListener("click", () => {
        buttons.forEach(button => button.setAttribute("aria-pressed", String(button === item)));
        const [label, r3, r4] = results[item.dataset.engine];
        get("#engine-label").firstChild.textContent = label;
        get("#ratio").firstChild.textContent = (r3 / r4).toFixed(2);
        get(".old b").textContent = r3.toFixed(3) + "초";
        get(".new b").textContent = r4.toFixed(3) + "초";
        get(".new i").style.setProperty("--portion", String(r4 / r3));
      });
    }
  }

  // Strictly for the four UTF-8, raw DEFLATE entries of the bundled example.
  // No visitor files or third-party archives enter this demonstration.
  function sampleEntries(buffer, names) {
    const view = new DataView(buffer);
    const uint16 = offset => view.getUint16(offset, true);
    const uint32 = offset => view.getUint32(offset, true);
    const nameAt = (offset, length) => new TextDecoder().decode(new Uint8Array(buffer, offset, length));
    const footer = buffer.byteLength - 22;
    const invalid = () => { throw new Error("Invalid example ZIP"); };
    if (footer < 0 || uint32(footer) !== 0x06054b50 || uint16(footer + 10) !== names.length) invalid();
    let index = uint32(footer + 16);
    const entries = names.map(name => {
      const local = uint32(index + 42);
      const crc = uint32(index + 16);
      const compressed = uint32(index + 20);
      const size = uint32(index + 24);
      if (uint32(index) !== 0x02014b50 || uint32(local) !== 0x04034b50 ||
          uint16(index + 10) !== 8 || uint16(local + 8) !== 8 ||
          crc !== uint32(local + 14) || size !== uint32(local + 22) ||
          compressed !== uint32(local + 18) || size > 128 * 1024 ||
          nameAt(index + 46, uint16(index + 28)) !== name ||
          nameAt(local + 30, uint16(local + 26)) !== name) invalid();
      const start = local + 30 + uint16(local + 26) + uint16(local + 28);
      if (start + compressed > index) invalid();
      index += 46 + uint16(index + 28) + uint16(index + 30) + uint16(index + 32);
      return { name, size, crc, data: new Uint8Array(buffer, start, compressed) };
    });
    if (index !== footer) invalid();
    return entries;
  }

  async function unpack(entry) {
    const content = new Uint8Array(entry.size);
    const reader = new Blob([entry.data]).stream()
      .pipeThrough(new DecompressionStream("deflate-raw")).getReader();
    let offset = 0;
    let crc = 0xffffffff;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      if (offset + value.length > entry.size) {
        await reader.cancel();
        throw new Error("Unexpected sample size");
      }
      content.set(value, offset);
      offset += value.length;
      for (const byte of value) {
        crc ^= byte;
        for (let bit = 0; bit < 8; bit++) {
          crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
        }
      }
    }
    if (offset !== entry.size || (~crc >>> 0) !== entry.crc) throw new Error("Sample CRC mismatch");
    return content;
  }

  async function loadSample() {
    if (location.protocol === "file:") {
      // Browsers block fetch() of neighbouring files. build.py generates an
      // identical, on-demand copy of the example for offline viewing.
      const script = document.createElement("script");
      script.src = "assets/sample-local.js";
      await new Promise((resolve, reject) => {
        script.onload = resolve;
        script.onerror = reject;
        document.head.append(script);
      });
      script.remove();
      const data = atob(window.binzipSample);
      delete window.binzipSample;
      return Uint8Array.from(data, char => char.charCodeAt(0)).buffer;
    }
    const response = await fetch("assets/binzip-sample.zip");
    if (!response.ok) throw new Error("Example not available");
    return response.arrayBuffer();
  }

  function setupDemo() {
    const toolbar = get(".toolbar");
    const fields = get(".files");
    const status = get(".archive-status");
    const viewer = get("#viewer");
    const body = get(".viewer-body");
    const labels = all("label", fields);
    const names = labels.map(label => get("span", label).textContent);
    const actions = all("button", toolbar);
    const selected = () => Number(get("input:checked", fields).value);
    let entries;
    let previewURL;

    function report(text, kind = "") {
      status.dataset.kind = kind;
      get("span", status).textContent = text;
    }

    try {
      new DecompressionStream("deflate-raw");
      if (typeof viewer.showModal !== "function") throw new Error();
    } catch {
      get("#demo-note").textContent = "이 브라우저에서는 예제 ZIP을 내려받아 Binzip으로 열어보세요.";
      return;
    }

    function setBusy(busy) {
      fields.disabled = busy;
      toolbar.setAttribute("aria-busy", String(busy));
      actions.forEach(button => {
        button.disabled = busy;
      });
    }

    function preview(name, blob, bytes) {
      get("#preview-name").textContent = name;
      if (blob.type.startsWith("text/")) {
        const text = document.createElement("pre");
        text.textContent = new TextDecoder().decode(bytes);
        body.replaceChildren(text);
      } else {
        const image = new Image();
        previewURL = URL.createObjectURL(blob);
        image.src = previewURL;
        image.alt = name;
        body.replaceChildren(image);
      }
      viewer.showModal();
    }

    function download(name, blob) {
      const link = document.createElement("a");
      link.href = URL.createObjectURL(blob);
      link.download = name;
      document.body.append(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(link.href), 30000);
    }

    viewer.addEventListener("close", () => {
      if (previewURL) URL.revokeObjectURL(previewURL);
      previewURL = null;
      body.replaceChildren();
    });
    viewer.addEventListener("click", event => {
      if (event.target !== viewer) return;
      const rect = viewer.getBoundingClientRect();
      if (event.clientX < rect.left || event.clientX > rect.right ||
          event.clientY < rect.top || event.clientY > rect.bottom) viewer.close();
    });
    fields.addEventListener("change", () => report(names[selected()] + " 선택"));
    toolbar.addEventListener("click", async event => {
      const action = event.target.closest("button");
      if (!action || action.disabled) return;
      const index = selected();
      setBusy(true);
      report("예제 ZIP을 읽는 중…");
      try {
        if (!entries) entries = sampleEntries(await loadSample(), names);
        if (action.id === "check") {
          for (const entry of entries) await unpack(entry);
          report("파일 4개 모두 정상 · CRC-32 일치", "success");
        } else {
          const entry = entries[index];
          const bytes = await unpack(entry);
          const type = { txt: "text/plain", svg: "image/svg+xml", webp: "image/webp" }[entry.name.split(".").pop()];
          const blob = new Blob([bytes], { type });
          if (action.id === "inspect") {
            setBusy(false);
            action.focus({ preventScroll: true });
            preview(entry.name, blob, bytes);
            report(entry.name + " 미리보기");
          } else {
            download(entry.name, blob);
            report(entry.name + " 풀기 완료", "success");
          }
        }
      } catch {
        entries = null;
        report("예제 ZIP을 읽을 수 없습니다. 다시 시도해 주세요.", "error");
      } finally {
        setBusy(false);
        if (document.activeElement === document.body) action.focus({ preventScroll: true });
      }
    });
    setBusy(false);
  }

  setupNavigation();
  setupDownloads();
  setupFormats();
  setupBenchmarks();
  setupPouch();
  setupDemo();
})();

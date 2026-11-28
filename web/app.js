// relhub download site: theme, copy buttons, catalog filters, channel tabs and
// version history. Loaded from 'self' only; every page works without it.
(function () {
  "use strict";

  var doc = document.documentElement;
  var base = (document.body && document.body.getAttribute("data-base")) || "";

  // ---------------------------------------------------------------- theme
  function storedTheme() {
    try { return localStorage.getItem("relhub-theme"); } catch (_) { return null; }
  }
  var t = storedTheme();
  if (t === "light" || t === "dark") doc.setAttribute("data-theme", t);
  document.addEventListener("click", function (e) {
    var b = e.target.closest && e.target.closest("[data-theme-toggle]");
    if (!b) return;
    var dark = doc.getAttribute("data-theme") === "dark" ||
      (!doc.getAttribute("data-theme") && window.matchMedia("(prefers-color-scheme: dark)").matches);
    var next = dark ? "light" : "dark";
    doc.setAttribute("data-theme", next);
    try { localStorage.setItem("relhub-theme", next); } catch (_) { /* private mode */ }
  });

  // ---------------------------------------------------------------- toast
  var toastTimer;
  function toast(msg, bad) {
    var el = document.getElementById("toast");
    if (!el) return;
    el.textContent = msg;
    el.className = "toast" + (bad ? " bad" : "");
    el.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { el.hidden = true; }, 3200);
  }

  // ---------------------------------------------------------------- copy
  function copyText(text, button) {
    function done() {
      var old = button.textContent;
      button.textContent = "已复制";
      button.classList.add("done");
      setTimeout(function () { button.textContent = old; button.classList.remove("done"); }, 1400);
    }
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).then(done, function () { toast("复制失败，请手动选择文本", true); });
      return;
    }
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    try { document.execCommand("copy"); done(); } catch (_) { toast("复制失败，请手动选择文本", true); }
    document.body.removeChild(ta);
  }
  document.addEventListener("click", function (e) {
    var b = e.target.closest && e.target.closest("[data-copy]");
    if (!b) return;
    var src = document.getElementById(b.getAttribute("data-copy"));
    if (src) copyText(src.textContent.trim(), b);
  });

  // ---------------------------------------------------------------- channel tabs
  document.addEventListener("click", function (e) {
    var a = e.target.closest && e.target.closest("[data-chan]");
    if (!a) return;
    e.preventDefault();
    var plat = a.closest(".plat");
    var want = a.getAttribute("data-chan");
    plat.querySelectorAll("[data-chan]").forEach(function (x) {
      x.setAttribute("aria-current", x === a ? "true" : "false");
    });
    plat.querySelectorAll(".chan").forEach(function (c) {
      c.classList.toggle("on", c.getAttribute("data-channel") === want);
    });
  });

  // ---------------------------------------------------------------- history
  function fmtSize(n) {
    if (n >= 1 << 30) return (n / (1 << 30)).toFixed(2) + " GiB";
    if (n >= 1 << 20) return (n / (1 << 20)).toFixed(1) + " MiB";
    if (n >= 1 << 10) return (n / (1 << 10)).toFixed(1) + " KiB";
    return n + " B";
  }
  function el(tag, text, cls) {
    var x = document.createElement(tag);
    if (text != null) x.textContent = text;
    if (cls) x.className = cls;
    return x;
  }
  document.querySelectorAll("details[data-history]").forEach(function (d) {
    d.addEventListener("toggle", function () {
      if (!d.open || d.getAttribute("data-loaded")) return;
      d.setAttribute("data-loaded", "1");
      var body = d.querySelector(".hist-body");
      var path = d.getAttribute("data-history");
      fetch(base + "/v1/apps/" + path + "/releases?limit=30", { headers: { Accept: "application/json" } })
        .then(function (r) { return r.json().then(function (j) { return { ok: r.ok, j: j }; }); })
        .then(function (res) {
          body.textContent = "";
          if (!res.ok) { body.appendChild(el("p", (res.j.error && res.j.error.message) || "加载失败", "muted")); return; }
          var list = res.j.releases || [];
          if (!list.length) { body.appendChild(el("p", "还没有历史版本。", "muted")); return; }
          var table = el("table", null, "hist-table");
          var head = el("tr");
          ["版本", "代码", "大小", "发布时间", ""].forEach(function (h) { head.appendChild(el("th", h)); });
          table.appendChild(head);
          list.forEach(function (r) {
            var tr = el("tr");
            tr.appendChild(el("td", r.versionName));
            tr.appendChild(el("td", "#" + r.versionCode));
            tr.appendChild(el("td", fmtSize(r.size)));
            tr.appendChild(el("td", (r.publishedAt || "").replace("T", " ").replace("Z", " UTC")));
            var td = el("td");
            var a = el("a", "下载");
            a.href = base + "/v1/apps/" + path + "/releases/" + r.versionCode + "/download";
            a.setAttribute("download", "");
            td.appendChild(a);
            tr.appendChild(td);
            table.appendChild(tr);
          });
          body.appendChild(table);
        })
        .catch(function () { body.textContent = "连不上服务器，请稍后再试"; d.removeAttribute("data-loaded"); });
    });
  });

  // ---------------------------------------------------------------- catalog
  var grid = document.getElementById("apps");
  if (!grid) return;
  var cards = Array.prototype.slice.call(grid.querySelectorAll(".card"));
  var q = document.getElementById("q");
  var sort = document.getElementById("sort");
  var count = document.getElementById("count");
  var empty = document.getElementById("empty");
  var segButtons = Array.prototype.slice.call(document.querySelectorAll("[data-os-filter]"));
  var os = (segButtons.filter(function (b) { return b.getAttribute("aria-pressed") === "true"; })[0] || { getAttribute: function () { return ""; } }).getAttribute("data-os-filter") || "";

  function apply() {
    var needle = (q && q.value || "").trim().toLowerCase();
    var shown = 0;
    cards.forEach(function (c) {
      var hay = c.getAttribute("data-search") || "";
      var oses = " " + (c.getAttribute("data-os") || "") + " ";
      var ok = (!needle || hay.indexOf(needle) >= 0) && (!os || oses.indexOf(" " + os + " ") >= 0);
      c.hidden = !ok;
      if (ok) shown++;
    });
    var key = sort ? sort.value : "updated";
    var sorted = cards.slice().sort(function (a, b) {
      if (key === "name") return (a.getAttribute("data-name") || "").localeCompare(b.getAttribute("data-name") || "", "zh-CN");
      if (key === "downloads") return (+b.getAttribute("data-downloads") || 0) - (+a.getAttribute("data-downloads") || 0);
      return (b.getAttribute("data-updated") || "").localeCompare(a.getAttribute("data-updated") || "");
    });
    sorted.forEach(function (c) { grid.insertBefore(c, empty); });
    if (count) count.textContent = shown + " / " + cards.length + " 个应用";
    if (empty) empty.hidden = shown !== 0;
  }
  segButtons.forEach(function (b) {
    b.addEventListener("click", function () {
      os = b.getAttribute("data-os-filter");
      segButtons.forEach(function (x) { x.setAttribute("aria-pressed", x === b ? "true" : "false"); });
      apply();
    });
  });
  if (q) {
    q.addEventListener("input", apply);
    document.addEventListener("keydown", function (e) {
      if (e.key === "/" && document.activeElement !== q && !/input|textarea/i.test(document.activeElement.tagName)) {
        e.preventDefault();
        q.focus();
      }
    });
  }
  if (sort) sort.addEventListener("change", apply);
  apply();
})();

// Daravel documentation site (the "Aurora" theme): search, copy buttons,
// highlighting, "on this page" scroll-spy, version switcher, landing tabs,
// the card spotlight. No dependencies; the pages read without it.
(function () {
  "use strict";
  var root = document.documentElement;
  // Marks that scripts run, so CSS only hides what this file can bring back
  // (the sidebar behind the menu button, the search and copy buttons).
  root.classList.add("js");

  // Language: the EN / ID choice is remembered, and a visitor arriving from
  // another site (a search engine, a README link) on a page in the other
  // language is sent to the same page in theirs. Links inside the site are
  // never redirected, so the switcher always works.
  var LANG_STORAGE = "daravel-lang";
  // Only a language the site has: the value goes into a selector below,
  // and one that is not "en" or "id" (a quote, a bracket) would make
  // querySelector throw and stop the rest of this setup.
  function storedLang() {
    var lang = null;
    try { lang = localStorage.getItem(LANG_STORAGE); } catch (e) { return null; }
    return lang === "en" || lang === "id" ? lang : null;
  }
  function fromThisSite() {
    try { return document.referrer && new URL(document.referrer).host === location.host; }
    catch (e) { return false; }
  }

  // The links this file makes join paths the generator wrote into the page
  // (data-docs-root, data-page, data-base, the version ids, the urls of the
  // search index), all relative to the page. A link is only followed when
  // it is such a path: no scheme ("javascript:", "https:"), no host ("//")
  // and no leading "/", so an attribute changed in the page can neither
  // run script nor lead off the site.
  var SITE_PATH = /^(?:\.\.\/)*[\w-][\w.\/#-]*$/;

  document.addEventListener("DOMContentLoaded", function () {
    var pageLang = root.getAttribute("lang");
    var wanted = storedLang();
    if (wanted && pageLang && wanted !== pageLang && !fromThisSite()) {
      var other = document.querySelector('.lang a[hreflang="' + wanted + '"]');
      if (other && other.getAttribute("aria-current") !== "true") {
        location.replace(other.href + location.hash);
        return;
      }
    }
    document.querySelectorAll(".lang a[hreflang]").forEach(function (link) {
      link.addEventListener("click", function () {
        try { localStorage.setItem(LANG_STORAGE, link.getAttribute("hreflang")); }
        catch (e) { /* private mode */ }
      });
    });

    var menu = document.querySelector("[data-menu-toggle]");
    var sidebar = document.querySelector(".sidebar");
    if (menu && sidebar) {
      menu.addEventListener("click", function () {
        var open = sidebar.classList.toggle("open");
        menu.setAttribute("aria-expanded", String(open));
      });
    }

    var versions = document.querySelector("[data-version-select]");
    if (versions) {
      // Each option names its version's page: the same page, or that
      // version's index page when it has no such page. It becomes the
      // select's data-page before the listener below, added after this
      // one, reads it.
      versions.addEventListener("change", function () {
        var option = versions.options[versions.selectedIndex];
        if (option && option.hasAttribute("data-page")) {
          versions.setAttribute("data-page", option.getAttribute("data-page"));
        }
      });
      versions.addEventListener("change", function () {
        var target = versions.getAttribute("data-docs-root") + versions.value + "/" +
          versions.getAttribute("data-page");
        if (SITE_PATH.test(target)) window.location.href = target;
      });
    }

    highlightAll();
    addCopyButtons();
    initTabs();
    initToc();
    initSearch();
    initSpotlight();
  });

  // Highlighting: a small tokenizer for the languages the guides use.
  var KEYWORDS = {
    dart: "abstract as assert async await base break case catch class const continue default deferred do dynamic else enum export extends extension external factory false final finally for Function get if implements import in interface is late library mixin new null on operator part required rethrow return sealed set show static super switch sync this throw true try typedef var void when while with yield",
    php: "abstract array as break case catch class clone const continue declare default do echo else elseif enum extends false final finally fn for foreach function global if implements instanceof interface match namespace new null private protected public readonly return static switch this throw true try use var while yield",
    bash: "if then else fi for do done case esac function export cd echo",
    yaml: "true false null",
    json: "true false null"
  };
  var LANGS = { sh: "bash", shell: "bash", console: "bash", yml: "yaml", dotenv: "bash", ini: "bash", caddyfile: "bash", nginx: "bash", dockerfile: "bash" };

  function escapeHtml(text) {
    return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  }
  function highlight(code, lang) {
    var words = KEYWORDS[lang];
    if (!words) return escapeHtml(code);
    var keywordSet = {};
    words.split(" ").forEach(function (w) { keywordSet[w] = true; });
    // Shell and YAML comments start with a # at the start of a line or
    // after a space or tab, never with //: a URL (https://..., #anchor)
    // stays text. The space before the # is matched too (no lookbehind,
    // which older Safari lacks) and written back as plain text.
    var shellLike = lang === "bash" || lang === "yaml";
    var comments = shellLike
      ? "(?:^|[ \\t])#[^\\n]*"
      : "\\/\\/[^\\n]*|\\/\\*[\\s\\S]*?\\*\\/" + (lang === "php" ? "|#[^\\n]*" : "");
    var pattern = new RegExp(
      "(" + comments + ")" +
      "|(r?'(?:\\\\.|[^'\\\\\\n])*'|r?\"(?:\\\\.|[^\"\\\\\\n])*\")" +
      "|\\b(\\d+(?:\\.\\d+)?)\\b" +
      "|(\\$?[A-Za-z_][A-Za-z0-9_]*)",
      "gm"
    );
    var out = "";
    var last = 0;
    code.replace(pattern, function (match, comment, string, number, word, index) {
      out += escapeHtml(code.slice(last, index));
      last = index + match.length;
      if (comment) {
        var lead = /^[ \t]/.test(comment) ? comment.charAt(0) : "";
        out += lead + '<span class="tok-c">' + escapeHtml(comment.slice(lead.length)) + "</span>";
      }
      else if (string) out += '<span class="tok-s">' + escapeHtml(string) + "</span>";
      else if (number) out += '<span class="tok-n">' + number + "</span>";
      else if (keywordSet[word]) out += '<span class="tok-k">' + word + "</span>";
      else if (/^[A-Z]/.test(word) && lang !== "bash") out += '<span class="tok-t">' + word + "</span>";
      else out += escapeHtml(word);
      return match;
    });
    return out + escapeHtml(code.slice(last));
  }
  function highlightAll() {
    document.querySelectorAll("pre code").forEach(function (block) {
      var match = /language-([\w-]+)/.exec(block.className);
      var lang = match ? match[1].toLowerCase() : "";
      lang = LANGS[lang] || lang;
      // A block the highlighter cannot read stays as it is; the rest of
      // the page setup still runs.
      try {
        block.innerHTML = highlight(block.textContent, lang);
      } catch (e) {}
    });
  }

  function copy(text, button) {
    var done = function () {
      var label = button.textContent;
      button.textContent = "Copied";
      setTimeout(function () { button.textContent = label; }, 1400);
    };
    if (navigator.clipboard) navigator.clipboard.writeText(text).then(done, function () {});
  }
  function addCopyButtons() {
    document.querySelectorAll(".prose pre, .pair pre, .way pre").forEach(function (pre) {
      var button = document.createElement("button");
      button.className = "copy";
      button.type = "button";
      button.textContent = "Copy";
      button.addEventListener("click", function () { copy(pre.querySelector("code").textContent, button); });
      pre.appendChild(button);
    });
    document.querySelectorAll("[data-copy]").forEach(function (button) {
      button.addEventListener("click", function () { copy(button.getAttribute("data-copy"), button); });
    });
  }

  function initTabs() {
    var tabs = Array.prototype.slice.call(document.querySelectorAll('.tabs [role="tab"]'));
    function select(tab, focus) {
      tabs.forEach(function (t) {
        var selected = t === tab;
        t.setAttribute("aria-selected", String(selected));
        t.tabIndex = selected ? 0 : -1;
        document.getElementById(t.getAttribute("aria-controls")).hidden = !selected;
      });
      if (focus) tab.focus();
    }
    tabs.forEach(function (tab, index) {
      tab.addEventListener("click", function () { select(tab, false); });
      tab.addEventListener("keydown", function (event) {
        var step = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
        if (step) {
          event.preventDefault();
          select(tabs[(index + step + tabs.length) % tabs.length], true);
        }
      });
    });
  }

  function initToc() {
    var links = Array.prototype.slice.call(document.querySelectorAll(".toc a"));
    if (!links.length || !("IntersectionObserver" in window)) return;
    var byId = {};
    links.forEach(function (link) { byId[link.getAttribute("href").slice(1)] = link; });
    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (!entry.isIntersecting) return;
        links.forEach(function (l) { l.classList.remove("active"); });
        var link = byId[entry.target.id];
        if (link) link.classList.add("active");
      });
    }, { rootMargin: "-80px 0px -70% 0px" });
    Object.keys(byId).forEach(function (id) {
      var heading = document.getElementById(id);
      if (heading) observer.observe(heading);
    });
  }

  // A soft glow that follows the pointer on cards, only on devices that can
  // hover and when motion is welcome.
  function initSpotlight() {
    if (!window.matchMedia || !window.matchMedia("(hover: hover) and (prefers-reduced-motion: no-preference)").matches) return;
    document.querySelectorAll(".card").forEach(function (card) {
      card.addEventListener("pointermove", function (event) {
        var box = card.getBoundingClientRect();
        card.style.setProperty("--x", (event.clientX - box.left) + "px");
        card.style.setProperty("--y", (event.clientY - box.top) + "px");
      });
    });
  }

  function initSearch() {
    var dialog = document.querySelector(".search-dialog");
    if (!dialog) return;
    var input = dialog.querySelector("input");
    var list = dialog.querySelector(".search-results");
    var indexUrl = dialog.getAttribute("data-index");
    var lang = dialog.getAttribute("data-lang");
    var base = dialog.getAttribute("data-base");
    var pages = null;
    var selected = 0;

    function load() {
      if (pages) return Promise.resolve(pages);
      return fetch(indexUrl).then(function (r) { return r.json(); }).then(function (data) {
        pages = data.pages;
        return pages;
      });
    }
    function open() {
      if (typeof dialog.showModal === "function") dialog.showModal(); else dialog.setAttribute("open", "");
      input.value = "";
      render([]);
      input.focus();
      load();
    }
    function render(results) {
      list.innerHTML = "";
      selected = 0;
      if (!input.value.trim()) return;
      if (!results.length) {
        var empty = document.createElement("li");
        empty.className = "search-empty";
        empty.textContent = 'No pages match "' + input.value + '".';
        list.appendChild(empty);
        return;
      }
      results.slice(0, 12).forEach(function (result) {
        var href = base + result.url;
        if (!SITE_PATH.test(href)) return;
        var item = document.createElement("li");
        item.setAttribute("role", "option");
        item.setAttribute("aria-selected", String(!list.firstChild));
        var link = document.createElement("a");
        link.href = href;
        link.textContent = result.title;
        var context = document.createElement("small");
        context.textContent = result.context;
        link.appendChild(context);
        item.appendChild(link);
        list.appendChild(item);
      });
    }
    function search(query) {
      var terms = query.toLowerCase().split(/\s+/).filter(Boolean);
      var results = [];
      (pages || []).forEach(function (page) {
        if (page.lang !== lang) return;
        var candidates = [{ title: page.title, url: page.url, context: page.category, text: page.title + " " + page.text, weight: 3 }];
        page.headings.forEach(function (h) {
          candidates.push({ title: h.text, url: page.url + "#" + h.id, context: page.title, text: h.text, weight: 2 });
        });
        candidates.forEach(function (c) {
          var haystack = c.text.toLowerCase();
          if (terms.every(function (t) { return haystack.indexOf(t) !== -1; })) {
            var titleHit = terms.every(function (t) { return c.title.toLowerCase().indexOf(t) !== -1; });
            results.push({ title: c.title, url: c.url, context: c.context, score: c.weight + (titleHit ? 5 : 0) });
          }
        });
      });
      return results.sort(function (a, b) { return b.score - a.score; });
    }
    function move(step) {
      var items = list.querySelectorAll('[role="option"]');
      if (!items.length) return;
      items[selected].setAttribute("aria-selected", "false");
      selected = (selected + step + items.length) % items.length;
      items[selected].setAttribute("aria-selected", "true");
      items[selected].scrollIntoView({ block: "nearest" });
    }

    document.querySelectorAll("[data-search-open]").forEach(function (b) { b.addEventListener("click", open); });
    document.addEventListener("keydown", function (event) {
      var typing = /input|textarea|select/i.test((event.target && event.target.tagName) || "");
      if ((event.key === "k" && (event.ctrlKey || event.metaKey)) || (event.key === "/" && !typing)) {
        event.preventDefault();
        open();
      }
    });
    input.addEventListener("input", function () {
      load().then(function () { render(search(input.value)); });
    });
    input.addEventListener("keydown", function (event) {
      if (event.key === "ArrowDown") { event.preventDefault(); move(1); }
      else if (event.key === "ArrowUp") { event.preventDefault(); move(-1); }
      else if (event.key === "Enter") {
        var current = list.querySelectorAll('[role="option"] a')[selected];
        if (current) window.location.href = current.href;
      }
    });
    dialog.addEventListener("click", function (event) { if (event.target === dialog) dialog.close(); });
  }
})();

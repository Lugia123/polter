//! The `view-markdown` page's pure half (task 3497, design t3494 §3).
//!
//! **Pure so that it can be tested without a WebView.** The page itself is
//! `index.html`; everything here takes values and returns values -- no
//! `document`, no `window.polter`, no clock. `index.html` is the only thing
//! that touches the DOM, and `markdown.test.mjs` runs this file directly
//! under `node --test`.
//!
//! Two kinds of thing live here:
//!
//!   * **The renderers.** They are the page's security boundary, and they are
//!     the reason no document can load or open anything: an image becomes
//!     text, raw HTML becomes text, a link becomes text. `renderMarkdown`
//!     adds the belt over them (`<img` cannot survive). The tests hold each
//!     of those to "the output contains no `<img` / no `href`", so a later
//!     edit that relaxes one is red at the assertion rather than at review.
//!
//!   * **The look.** `cssTokens()` turns the host's `look()` answer into the
//!     custom properties the page paints with. The size is the host's floor
//!     (`max(body, min)`) and the source view's line height is the host's
//!     point size with `px` written on it -- the mistake `edit-text` already
//!     documents: 20 is both a plausible multiplier and a plausible height.
//!
//! **The look is one source, and the page keeps no palette of its own.** The
//! seven syntax colours and the Markdown reading numbers live once, in
//! `src/input/control-room-look.json` (design 3494 §3.2/§3.4), are generated
//! into both hosts, and reach this page only through `look()`:
//! `colours.syntax_*` and `markdown.*`. `cssTokens()` forwards them; if a
//! host does not answer with them, the syntax spans simply inherit the text
//! colour and the CSS's structural fallbacks hold the layout. **A missing key
//! is never answered with a second palette.** The test holds every shared
//! colour to 4.5:1 against the host's `surface_row` for its theme. Nothing
//! here is copied from MarkView: the hues were chosen in the design, checked
//! against the real row colours, and the values are the design's table.
(function (root, factory) {
  var api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  root.PV = api;
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  // The look's syntax keys, **by name only**: the seven values live once, in
  // `src/input/control-room-look.json`, and arrive as
  // `look.colours.syntax_*`. This file has no palette to fall back to.
  var SYNTAX_TOKENS = [
    "keyword", "string", "number", "comment",
    "function", "type", "punctuation"
  ];

  // Design §3.6: a ceiling on the contents, so an enormous document cannot
  // turn the sidebar into a second scroll problem.
  var MAX_TOC = 200;

  function isNum(v) {
    return typeof v === "number" && isFinite(v);
  }

  function cssTokens(look) {
    look = look || {};
    var out = {};

    var c = look.colours || {};
    var colours = {
      "--pv-text": c.text,
      "--pv-secondary": c.text_secondary,
      "--pv-tertiary": c.text_tertiary,
      "--pv-ground": c.well,
      "--pv-row": c.row,
      "--pv-line": c.line,
      "--pv-line-faint": c.line_faint,
      "--pv-accent": c.attention,
      "--pv-problem": c.problem
    };
    for (var key in colours) {
      if (typeof colours[key] === "string" && colours[key]) out[key] = colours[key];
    }
    // The seven syntax colours, forwarded by their shared names. A host with
    // no answer leaves them unset, and the page's `var(--pv-syn-*, inherit)`
    // draws the code in the text colour -- the safe fallback, not a palette.
    for (var i = 0; i < SYNTAX_TOKENS.length; i++) {
      var token = SYNTAX_TOKENS[i];
      var colour = c["syntax_" + token];
      if (typeof colour === "string" && colour) {
        out["--pv-syn-" + token] = colour;
      }
    }

    var f = look.font || {};
    if (typeof f.ui === "string" && f.ui) {
      out["--pv-font-ui"] = '"' + f.ui + '", system-ui, sans-serif';
    }
    if (typeof f.mono === "string" && f.mono) {
      out["--pv-font-mono"] = '"' + f.mono + '", monospace';
    }

    var s = look.size || {};
    var body = isNum(s.body) ? s.body : null;
    var min = isNum(s.min) ? s.min : null;
    var size = min !== null ? Math.max(body === null ? min : body, min) : body;
    if (size !== null) out["--pv-size"] = size + "px";
    if (isNum(s.line_height)) out["--pv-source-line"] = s.line_height + "px";

    // The Markdown reading numbers, from the same shared source. A line
    // height is the CSS multiplier it says it is; a heading is in points,
    // like `size.body`; `measure_ch` is a number of `ch`. Unset keys leave
    // the CSS's structural fallbacks in charge.
    var m = look.markdown || {};
    if (isNum(m.body_line_height)) out["--pv-line-body"] = String(m.body_line_height);
    if (isNum(m.code_line_height)) out["--pv-line-code"] = String(m.code_line_height);
    if (isNum(m.measure_ch)) out["--pv-measure"] = m.measure_ch + "ch";
    for (var n = 1; n <= 6; n++) {
      var heading = m["heading_" + n];
      if (isNum(heading)) out["--pv-h" + n] = heading + "px";
    }

    var r = look.radius || {};
    if (isNum(r.card)) out["--pv-radius"] = r.card + "px";

    return out;
  }

  // ---- Contents ----------------------------------------------------------
  //
  // Design §3.6: the entries come from the rendered `h1`–`h3`, never from the
  // source. A heading's text is whatever ended up on screen, so the id is a
  // function of that, with duplicates numbered -- and the allowed characters
  // are letters, digits, space, `-` and `_`, which is what keeps an id (and
  // the `href="#..."` built from it) from carrying markup or a second scheme.
  function slug(text) {
    var s = String(text == null ? "" : text).trim().toLowerCase();
    s = s.replace(/[^\p{L}\p{N}\s_-]+/gu, "");
    s = s.replace(/\s+/g, "-");
    s = s.replace(/^-+|-+$/g, "");
    return s;
  }

  function assignIds(items) {
    var seen = Object.create(null);
    var out = [];
    for (var i = 0; i < items.length; i++) {
      var base = slug(items[i].text) || "section";
      var id = base;
      var n = 1;
      while (seen[id]) {
        n += 1;
        id = base + "-" + n;
      }
      seen[id] = true;
      out.push({ level: items[i].level, text: items[i].text, id: id });
    }
    return out;
  }

  // The heading whose top is nearest above the reading line: the last one at
  // or above `threshold`, and the first one when even that is below it.
  function currentIndex(tops, threshold) {
    if (!tops || !tops.length) return -1;
    var index = -1;
    for (var i = 0; i < tops.length; i++) {
      if (tops[i] <= threshold) index = i;
      else break;
    }
    return index < 0 ? 0 : index;
  }

  function isWide(clientWidth, scrollWidth) {
    return isNum(clientWidth) && isNum(scrollWidth) && scrollWidth > clientWidth + 1;
  }

  // ---- Renderers ---------------------------------------------------------
  //
  // marked 12's renderers take positional arguments, not tokens:
  // `image(href, title, text)`, `link(href, title, text)`,
  // `html(raw, block)` and `code(text, lang, escaped)`.
  var ESCAPES = {
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#39;"
  };

  function defaultEsc(s) {
    return String(s).replace(/[&<>"']/g, function (c) {
      return ESCAPES[c];
    });
  }

  function createRenderers(env) {
    env = env || {};
    var esc = typeof env.esc === "function" ? env.esc : defaultEsc;
    var say = typeof env.say === "function" ? env.say : function (key) { return key; };
    var hljs = env.hljs || null;

    return {
      image: function (href, title, alt) {
        var target = href ? String(href) : "";
        var text = alt ? String(alt) : "";
        var out = '<span class="pv-image">' +
          '<span class="pv-image-badge">[' + esc(say("image")) + "]</span>";
        if (text) out += ' <span class="pv-image-alt">' + esc(text) + "</span>";
        if (target) {
          var scheme = /^[a-z][a-z0-9+.-]*:/i.exec(target);
          var remote = scheme !== null && !/^file:/i.test(target);
          out += ' <span class="pv-image-target">' +
            (remote ? esc(say("remote")) + " · " : "") + esc(target) + "</span>";
        }
        if (title) out += ' <span class="pv-image-title">' + esc(String(title)) + "</span>";
        return out + "</span>";
      },

      link: function (href, title, text) {
        var target = href ? String(href) : "";
        // `text` is marked's own rendering of the inner tokens, not raw
        // source: inline HTML inside it has already passed through the
        // `html` renderer below and is text, and an image inside it is
        // already a chip. Inserting that rendering is what keeps `[**go**]`
        // and `[![alt](x)](url)` looking like what they say.
        var label = text ? String(text) : "";
        if (!target || target === label) {
          return '<span class="pv-link">' + label + "</span>";
        }
        return '<span class="pv-link">' + label +
          ' <span class="pv-link-target">' + esc(target) + "</span></span>";
      },

      html: function (raw) {
        return esc(raw || "");
      },

      // GFM task lists render as `<input type="checkbox">` by default; the
      // design asks for a drawn box and no form control (there is nothing
      // here to operate, and a disabled input still reads as a control).
      checkbox: function (checked) {
        return '<span class="pv-task' + (checked ? " on" : "") +
          '" role="checkbox" aria-checked="' + (checked ? "true" : "false") +
          '" aria-disabled="true"></span> ';
      },

      code: function (source, infostring) {
        var text = source ? String(source) : "";
        var lang = String(infostring || "").trim().split(/\s+/)[0];
        var highlighted = false;
        var body;
        if (lang && hljs && typeof hljs.getLanguage === "function" && hljs.getLanguage(lang)) {
          try {
            body = hljs.highlight(text, { language: lang, ignoreIllegals: true }).value;
            highlighted = true;
          } catch (e) {
            body = esc(text);
          }
        } else {
          body = esc(text);
        }
        var codeClass = (lang ? "language-" + esc(lang) : "") + (highlighted ? " hljs" : "");
        var label = lang ? '<span class="pv-code-lang">' + esc(lang) + "</span>" : "";
        return '<div class="pv-code">' + label +
          "<pre" + (label ? ' class="has-lang"' : "") + ">" +
          "<code" + (codeClass ? ' class="' + codeClass + '"' : "") + ">" +
          body + "</code></pre></div>";
      }
    };
  }

  // Installs the renderers on the `marked` build the page loaded. Kept apart
  // from `renderMarkdown` so the page configures once and the tests can use
  // the same build for every case.
  function configure(marked, env) {
    if (!marked || typeof marked.use !== "function") return false;
    marked.use({
      gfm: true,
      breaks: false,
      async: false,
      renderer: createRenderers(env)
    });
    return true;
  }

  function renderMarkdown(text, env) {
    env = env || {};
    var marked = env.marked;
    var source = String(text == null ? "" : text);
    var esc = typeof env.esc === "function" ? env.esc : defaultEsc;
    if (!marked || typeof marked.parse !== "function") {
      return "<pre>" + esc(source) + "</pre>";
    }
    configure(marked, env);
    var html;
    try {
      html = marked.parse(source);
    } catch (e) {
      return "<pre>" + esc(source) + "</pre>";
    }
    // The belt over the renderers' braces: `<img` cannot be produced by any
    // of them, but if a marked release ever emits one another way it is text
    // here too. Text that *says* `<img` is already escaped to `&lt;img`, so
    // this cannot corrupt a code sample.
    return String(html).replace(/<img\b/gi, "&lt;img");
  }

  // ---- The rendered document (DOM helpers; the page calls these) ---------

  // Wraps every table so a wide one scrolls on its own instead of widening
  // the reading column (design §3.5). The wrapper is `display: contents`
  // until it is needed: a table that fits stays a direct child of the
  // reading column, so its sticky header is resolved against `main`. A
  // wrapper with `overflow-x: auto` from the start would be the scroll
  // container in both axes and no header would ever stick.
  function decorateDocument(root, doc) {
    var tables = root.querySelectorAll("table");
    for (var i = 0; i < tables.length; i++) {
      var table = tables[i];
      if (table.parentNode && table.parentNode.classList &&
          table.parentNode.classList.contains("pv-table-scroll")) continue;
      var wrap = doc.createElement("div");
      wrap.className = "pv-table-scroll";
      table.parentNode.insertBefore(wrap, table);
      wrap.appendChild(table);
    }
    return tables.length;
  }

  // `available` is the reading column's content width. The table's own rect
  // is the honest measure in both states: while the wrapper is
  // `display: contents` the table is laid out against the column, and once
  // it is `display: block` an over-wide table still lays out wider than the
  // column and scrolls.
  function markWideTables(root, available, hint) {
    if (!isNum(available) || available <= 0) return 0;
    var wraps = root.querySelectorAll(".pv-table-scroll");
    var wide = 0;
    for (var i = 0; i < wraps.length; i++) {
      var table = wraps[i].querySelector("table");
      var isW = table !== null &&
        table.getBoundingClientRect().width > available + 1;
      wraps[i].classList.toggle("is-wide", isW);
      if (isW) wide += 1;
      if (hint) {
        if (isW) wraps[i].setAttribute("aria-label", hint);
        else wraps[i].removeAttribute("aria-label");
      }
    }
    return wide;
  }

  function headingsFrom(root) {
    var nodes = root.querySelectorAll("h1, h2, h3");
    var items = [];
    for (var i = 0; i < nodes.length && items.length < MAX_TOC; i++) {
      items.push({
        level: Number(nodes[i].tagName.charAt(1)),
        text: (nodes[i].textContent || "").trim(),
        node: nodes[i]
      });
    }
    return items;
  }

  return {
    SYNTAX_TOKENS: SYNTAX_TOKENS,
    MAX_TOC: MAX_TOC,
    cssTokens: cssTokens,
    slug: slug,
    assignIds: assignIds,
    currentIndex: currentIndex,
    isWide: isWide,
    createRenderers: createRenderers,
    configure: configure,
    renderMarkdown: renderMarkdown,
    decorateDocument: decorateDocument,
    markWideTables: markWideTables,
    headingsFrom: headingsFrom
  };
});

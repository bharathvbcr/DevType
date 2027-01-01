(function () {
  "use strict";

  var renderSequence = 0;
  var currentTheme = null;

  var ALLOWED_HTML_TAGS = [
    "h1", "h2", "h3", "h4", "h5", "h6",
    "p", "br", "hr",
    "strong", "em", "del", "code", "pre",
    "ul", "ol", "li", "input",
    "blockquote",
    "table", "thead", "tbody", "tr", "th", "td",
    "a", "span", "div"
  ];

  var ALLOWED_HTML_ATTR = [
    "href", "class", "align", "start",
    "type", "disabled", "checked",
    "colspan", "rowspan"
  ];

  var ALLOWED_URI_REGEXP = /^(?:https?|mailto):/i;

  function configureMermaid(isDark) {
    if (typeof window.mermaid === "undefined") {
      return;
    }
    var targetTheme = isDark ? "dark" : "default";
    if (currentTheme === targetTheme) {
      return;
    }
    currentTheme = targetTheme;
    window.mermaid.initialize({
      startOnLoad: false,
      theme: targetTheme,
      securityLevel: "strict",
      suppressErrorRendering: true,
      htmlLabels: false,
      flowchart: {
        htmlLabels: false
      }
    });
  }

  function sanitizeHTML(rawHTML) {
    if (typeof window.DOMPurify === "undefined") {
      return "";
    }
    return window.DOMPurify.sanitize(rawHTML, {
      ALLOWED_TAGS: ALLOWED_HTML_TAGS,
      ALLOWED_ATTR: ALLOWED_HTML_ATTR,
      ALLOWED_URI_REGEXP: ALLOWED_URI_REGEXP,
      FORBID_TAGS: ["script", "style", "iframe", "object", "embed", "img", "form"],
      FORBID_ATTR: ["style", "onerror", "onload", "onclick", "onmouseover"]
    });
  }

  var SAFE_SVG_URI_PROTOCOLS = {
    "https:": true,
    "http:": true,
    "mailto:": true
  };

  function getSafeMermaidSvgUri(rawUrl) {
    if (typeof rawUrl !== "string") {
      return null;
    }
    for (var i = 0; i < rawUrl.length; i++) {
      var code = rawUrl.charCodeAt(i);
      if (code <= 0x1f || code === 0x7f) {
        return null;
      }
    }
    var trimmed = rawUrl.trim();
    if (!trimmed || /^(?:[/\\]{2}|\\)/.test(trimmed)) {
      return null;
    }
    if (trimmed.charAt(0) === "#") {
      return trimmed;
    }
    try {
      var parsed = new URL(trimmed);
      return SAFE_SVG_URI_PROTOCOLS[parsed.protocol] ? parsed.href : null;
    } catch (_err) {
      return null;
    }
  }

  function sanitizeSVG(rawSVG) {
    if (typeof window.DOMPurify === "undefined") {
      return "";
    }
    if (typeof rawSVG !== "string" || !rawSVG.trim()) {
      return "";
    }
    var enforceSvgUriHook = function (_currentNode, data) {
      var attrName = (data.attrName || "").toLowerCase();
      if (attrName !== "href" && attrName !== "xlink:href" && attrName !== "src") {
        return;
      }
      var safeUri = getSafeMermaidSvgUri(data.attrValue);
      if (safeUri === null) {
        data.keepAttr = false;
        data.attrValue = "";
        return;
      }
      data.attrValue = safeUri;
    };

    window.DOMPurify.addHook("uponSanitizeAttribute", enforceSvgUriHook);
    try {
      return window.DOMPurify.sanitize(rawSVG, {
        USE_PROFILES: { svg: true, svgFilters: true },
        FORBID_TAGS: ["script", "foreignObject", "iframe", "object", "embed", "image", "feImage"],
        FORBID_ATTR: ["onerror", "onload", "onclick", "onmouseover"]
      });
    } finally {
      window.DOMPurify.removeHook("uponSanitizeAttribute", enforceSvgUriHook);
    }
  }

  function buildMermaidFallback(sourceText, errorMessage) {
    var wrapper = document.createElement("div");
    wrapper.className = "mermaid-fallback";
    wrapper.setAttribute("data-mermaid-fallback", "true");

    var banner = document.createElement("div");
    banner.className = "mermaid-error-banner";
    banner.textContent = errorMessage
      ? "Mermaid diagram syntax error: " + errorMessage
      : "Mermaid diagram syntax error — showing raw code.";

    var pre = document.createElement("pre");
    var code = document.createElement("code");
    code.className = "language-mermaid";
    code.textContent = sourceText;
    pre.appendChild(code);

    wrapper.appendChild(banner);
    wrapper.appendChild(pre);
    return wrapper;
  }

  function extractErrorMessage(err) {
    if (!err) {
      return "";
    }
    var raw = typeof err === "string" ? err : (err.message || String(err));
    var firstLine = raw.split(/\r?\n/)[0] || "";
    return firstLine.trim().slice(0, 160);
  }

  async function renderMermaidBlocks(root, seq) {
    var codeBlocks = Array.prototype.slice.call(
      root.querySelectorAll("pre > code.language-mermaid")
    );
    var renderedCount = 0;
    var errorCount = 0;

    if (codeBlocks.length === 0) {
      return { renderedCount: 0, errorCount: 0 };
    }

    for (var i = 0; i < codeBlocks.length; i++) {
      if (seq !== renderSequence) {
        return null;
      }
      var codeEl = codeBlocks[i];
      var preEl = codeEl.parentElement;
      if (!preEl || !preEl.parentElement) {
        continue;
      }
      var source = (codeEl.textContent || "").trim();
      if (!source) {
        preEl.replaceWith(buildMermaidFallback("", "Empty Mermaid diagram."));
        errorCount += 1;
        continue;
      }

      if (typeof window.mermaid === "undefined") {
        preEl.replaceWith(buildMermaidFallback(source, "Mermaid renderer unavailable."));
        errorCount += 1;
        continue;
      }

      var diagramID = "devtype-mermaid-" + seq + "-" + i;
      try {
        var result = await window.mermaid.render(diagramID, source);
        if (seq !== renderSequence) {
          return null;
        }
        var svgMarkup = result && typeof result.svg === "string" ? result.svg : "";
        var cleanSVG = sanitizeSVG(svgMarkup);
        if (!cleanSVG || cleanSVG.indexOf("<svg") === -1) {
          preEl.replaceWith(buildMermaidFallback(source, "Unable to render diagram SVG."));
          errorCount += 1;
          continue;
        }
        var container = document.createElement("div");
        container.className = "mermaid-diagram";
        container.setAttribute("data-mermaid-rendered", "true");
        container.innerHTML = cleanSVG;
        preEl.replaceWith(container);
        renderedCount += 1;
      } catch (err) {
        if (seq !== renderSequence) {
          return null;
        }
        // Clean up any temporary detached node mermaid may have created on parse failure.
        var stray = document.getElementById("d" + diagramID) || document.getElementById(diagramID);
        if (stray && stray.parentElement) {
          stray.parentElement.removeChild(stray);
        }
        preEl.replaceWith(buildMermaidFallback(source, extractErrorMessage(err)));
        errorCount += 1;
      }
    }

    return { renderedCount: renderedCount, errorCount: errorCount };
  }

  window.devtypeRenderPreview = async function (payload) {
    var seq = ++renderSequence;
    document.documentElement.dataset.renderState = "rendering";

    var data = payload || {};
    var isDark = data.theme === "dark";
    document.body.classList.toggle("theme-dark", isDark);
    document.body.classList.toggle("theme-light", !isDark);

    if (typeof data.fontSize === "number" && data.fontSize >= 10 && data.fontSize <= 28) {
      document.documentElement.style.setProperty("--font-size", data.fontSize + "px");
    }

    configureMermaid(isDark);

    var root = document.getElementById("preview-root");
    if (!root) {
      document.documentElement.dataset.renderState = "ready";
      return;
    }

    var rawHTML = typeof data.html === "string" ? data.html : "";
    if (!rawHTML.trim()) {
      root.innerHTML = "";
      document.documentElement.dataset.mermaidRenderedCount = "0";
      document.documentElement.dataset.mermaidErrorCount = "0";
      document.documentElement.dataset.renderState = "ready";
      return;
    }

    root.innerHTML = sanitizeHTML(rawHTML);

    var inputs = root.querySelectorAll("input");
    for (var idx = 0; idx < inputs.length; idx++) {
      inputs[idx].type = "checkbox";
      inputs[idx].disabled = true;
    }

    var stats = await renderMermaidBlocks(root, seq);
    if (stats && seq === renderSequence) {
      document.documentElement.dataset.mermaidRenderedCount = String(stats.renderedCount);
      document.documentElement.dataset.mermaidErrorCount = String(stats.errorCount);
      document.documentElement.dataset.renderState = "ready";
    }
  };

  window.devtypeSanitizeSVG = sanitizeSVG;
  document.documentElement.dataset.renderState = "loaded";
})();

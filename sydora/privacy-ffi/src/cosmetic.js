// The page side of Sydora's cosmetic filter. src/cosmetic.rs calls this
// function with the filter's data for one document; the engine runs it in an
// isolated world (engine/chromium/sydora/cosmetic_filter.mm), where the page
// can't see it. Filter lists are untrusted: their text is only ever used as
// selectors, as declarations Rust checked, or as arguments of the operators
// below. It never becomes script.
//
// data: { hide: [selector], procedural: [{selector: [operator], action}], generic: bool }
(data) => {
  const KEY = "__sydoraCosmetic";
  if (globalThis[KEY]) return;

  const MAX_NAMES = 4000; // per report, of each kind
  // Per report, of each kind: escaped as JSON it stays below the engine's
  // limit (kMaxReportBytes), so no report is dropped.
  const MAX_CHARACTERS = 40000;
  const MAX_SEEN = 50000;
  const MAX_CHANGED = 2000; // beyond it, look at the whole document once

  // A constructed sheet: unlike <style>, no page policy (CSP) refuses it and
  // it exists before the document has a root element.
  const sheet = new CSSStyleSheet();
  const adopt = () => {
    const sheets = [...document.adoptedStyleSheets];
    if (!sheets.includes(sheet)) document.adoptedStyleSheets = [...sheets, sheet];
  };
  const addRule = (selector, declarations) => {
    try {
      sheet.insertRule(`${selector}{${declarations}}`, sheet.cssRules.length);
    } catch {
      // A selector this engine doesn't know: that rule alone is lost.
    }
  };
  const hide = (selectors) => {
    for (const selector of selectors) addRule(selector, "display:none!important");
  };

  // "text" or "/pattern/flags", as filter lists write it.
  const matcher = (arg) => {
    const pattern = /^\/(.*)\/([a-z]*)$/s.exec(arg);
    if (!pattern) return (text) => text.includes(arg);
    const regex = new RegExp(pattern[1], pattern[2].replace(/[gy]/g, ""));
    return (text) => regex.test(text);
  };
  const exactly = (arg) =>
    arg.startsWith("/") ? matcher(arg) : (text) => text === arg;
  const unquoted = (text) => text.trim().replace(/^(["'])(.*)\1$/s, "$2");

  const matchesCss = (pseudo) => (arg) => {
    const colon = arg.indexOf(":");
    const property = arg.slice(0, colon).trim();
    const matches = exactly(arg.slice(colon + 1).trim());
    return (element) =>
      matches(getComputedStyle(element, pseudo).getPropertyValue(property)) ? [element] : [];
  };

  // Each makes, from its argument, a function from one element to the
  // elements that go on to the next operator.
  const OPERATORS = {
    "css-selector": (arg) => {
      const selector = arg.trimStart();
      const rest = selector.slice(1).trim();
      if (selector.startsWith("+")) {
        return ({ nextElementSibling: next }) => (next?.matches(rest) ? [next] : []);
      }
      if (selector.startsWith("~")) {
        return (element) => {
          const found = [];
          for (let next = element.nextElementSibling; next; next = next.nextElementSibling) {
            if (next.matches(rest)) found.push(next);
          }
          return found;
        };
      }
      if (selector.startsWith(">") || selector !== arg) {
        return (element) => element.querySelectorAll(`:scope ${selector}`);
      }
      return (element) => (element.matches(selector) ? [element] : []);
    },
    "has-text": (arg) => {
      const matches = matcher(arg);
      return (element) => (matches(element.textContent) ? [element] : []);
    },
    "matches-attr": (arg) => {
      const split = /^("[^"]*"|'[^']*'|[^=]*)(?:=(.*))?$/s.exec(arg);
      const name = exactly(unquoted(split[1]));
      const value = split[2] === undefined ? () => true : exactly(unquoted(split[2]));
      return (element) =>
        [...element.attributes].some((a) => name(a.name) && value(a.value)) ? [element] : [];
    },
    "matches-css": matchesCss(null),
    "matches-css-before": matchesCss("::before"),
    "matches-css-after": matchesCss("::after"),
    "matches-path": (arg) => {
      const matches = matcher(arg);
      return (element) => (matches(location.pathname + location.search) ? [element] : []);
    },
    "min-text-length": (arg) => {
      const length = Number(arg);
      return (element) => (element.textContent.length >= length ? [element] : []);
    },
    upward: (arg) => {
      const levels = Number(arg);
      return (element) => {
        let up = element.parentElement;
        if (!Number.isInteger(levels)) up = up?.closest(arg);
        else for (let i = 1; up && i < levels; i++) up = up.parentElement;
        return up ? [up] : [];
      };
    },
    xpath: (arg) => (element) => {
      const found = document.evaluate(arg, element, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
      return Array.from({ length: found.snapshotLength }, (_, i) => found.snapshotItem(i)).filter(
        (node) => node instanceof Element,
      );
    },
  };

  const act = (element, action) => {
    // No rule of a list may take the whole page away.
    const whole = element === document.documentElement || element === document.body;
    if (whole && (!action || action.type === "remove")) return;
    switch (action?.type) {
      case undefined:
        element.style.setProperty("display", "none", "important");
        break;
      case "remove":
        element.remove();
        break;
      case "style":
        if (!element.style.cssText.endsWith(action.arg)) element.style.cssText += `;${action.arg}`;
        break;
      case "remove-attr":
        element.removeAttribute(action.arg);
        break;
      case "remove-class":
        element.classList.remove(action.arg);
        break;
    }
  };

  const compile = ({ selector: operators, action }) => {
    const [first, ...others] = operators;
    if (first.type === "css-selector" && !others.length) {
      if (!action) return hide([first.arg]);
      if (action.type === "style") return addRule(first.arg, action.arg);
    }
    const steps = (first.type === "css-selector" ? others : operators).map(({ type, arg }) =>
      OPERATORS[type](arg),
    );
    // "div > :has-text(…)": what follows the combinator is any element.
    const start = first.type === "css-selector" ? first.arg.replace(/[>+~\s]\s*$/, "$&*") : null;
    return () => {
      let elements = start
        ? [...document.querySelectorAll(start)]
        : [document.documentElement].filter(Boolean);
      for (const step of steps) elements = [...new Set(elements.flatMap((e) => [...step(e)]))];
      for (const element of elements) act(element, action);
    };
  };

  hide(data.hide);
  const procedures = [];
  for (const rule of data.procedural) {
    try {
      const procedure = compile(rule);
      if (procedure) procedures.push(procedure);
    } catch {
      // An operator or argument this version doesn't know: skip the rule.
    }
  }
  adopt();

  let changed = new Set();
  let everything = true;
  const seen = { classes: new Set(), ids: new Set() };
  const waiting = { classes: [], ids: [] };

  const note = (kind, name) => {
    if (!name || name.length > 200 || seen[kind].size >= MAX_SEEN || seen[kind].has(name)) return;
    seen[kind].add(name);
    waiting[kind].push(name);
  };
  const noteElement = (element) => {
    if (typeof element.id === "string") note("ids", element.id);
    for (const name of element.classList) note("classes", name);
  };

  if (data.generic || procedures.length) {
    new MutationObserver((records) => {
      if (everything) return;
      for (const { type, target, addedNodes } of records) {
        if (type === "attributes") changed.add(target);
        else for (const node of addedNodes) if (node.nodeType === Node.ELEMENT_NODE) changed.add(node);
      }
      if (changed.size > MAX_CHANGED) everything = true;
    }).observe(document, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["class", "id"],
    });
  }

  const take = (names) => {
    let count = 0;
    for (let characters = 0; count < names.length && count < MAX_NAMES; count++) {
      characters += names[count].length;
      if (characters > MAX_CHARACTERS) break;
    }
    return names.splice(0, count);
  };

  // What appeared since the last call: { classes, ids }, or null.
  const report = () => {
    adopt();
    if (everything || changed.size) {
      for (const procedure of procedures) {
        try {
          procedure();
        } catch {
          // A selector this engine doesn't know.
        }
      }
      if (data.generic) {
        const roots = everything ? [document] : [...changed];
        for (const root of roots) {
          if (root !== document) noteElement(root);
          for (const element of root.querySelectorAll("[class],[id]")) noteElement(element);
        }
      }
      changed = new Set();
      everything = false;
    }
    if (!waiting.classes.length && !waiting.ids.length) return null;
    return { classes: take(waiting.classes), ids: take(waiting.ids) };
  };

  globalThis[KEY] = { hide, report };
}

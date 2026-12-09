import AppKit
import OpenArchCore

/// The color a page shows at its edges: its body's background, else its
/// root's, else its theme-color (for the system's light or dark mode). With
/// the sidebar hidden the frame around a lone page takes it, so the page
/// reaches the window's edges instead of floating in a ring of glass that
/// shows whatever lies behind the window.
enum PageColor {
    /// Runs in the page; returns "#rrggbb" or "" (nothing opaque). A canvas
    /// turns any CSS color into "#rrggbb" when it is opaque and into
    /// "rgba(…)" when it is not, which the parser then refuses.
    static let script = """
        (() => {
          const ctx = document.createElement('canvas').getContext('2d');
          const norm = c => { if (!c) return ''; ctx.fillStyle = '#010203'; ctx.fillStyle = c; return ctx.fillStyle; };
          const opaque = c => /^#[0-9a-f]{6}$/i.test(c) && c.toLowerCase() !== '#010203' ? c : '';
          const bg = el => el ? opaque(norm(getComputedStyle(el).backgroundColor)) : '';
          let color = bg(document.body) || bg(document.documentElement);
          if (!color) {
            for (const m of document.querySelectorAll('meta[name="theme-color"]')) {
              const media = m.getAttribute('media');
              if (media && !matchMedia(media).matches) continue;
              color = opaque(norm(m.content));
              if (color) break;
            }
          }
          return color;
        })()
        """

    /// The page's answer, checked: only an opaque "#rrggbb" becomes a color.
    static func parse(_ value: String?) -> NSColor? {
        guard let value, value.count == 7, value.hasPrefix("#"),
              value.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
        return NSColor(hex: value)
    }

    /// Reads |page|'s color; |completion| gets nil for a page that is not
    /// Chrome's, has no browser yet, or shows nothing opaque.
    @MainActor
    static func sample(_ page: any OACPage, completion: @escaping @MainActor (NSColor?) -> Void) {
        guard let pane = page as? OACPane else { return completion(nil) }
        pane.callDevToolsMethod("Runtime.evaluate", params: ["expression": script, "returnByValue": true]) { result in
            let value = (result?["result"] as? [String: Any])?["value"] as? String
            completion(parse(value))
        }
    }
}

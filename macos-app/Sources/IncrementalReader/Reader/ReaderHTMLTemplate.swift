import Foundation

enum ReaderHTMLTemplate {
    static func jsStringLiteral(_ str: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [str], options: []),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            return String(arrStr.dropFirst().dropLast())
        }
        return "\"\""
    }

    /// Rewrite SuperMemo `[PrimaryStorage]`, `../9\97.gif`, Wine `file://Z:/Users/...`,
    /// AND legacy `irmedia://local/file%3A///Z:...` into clean same-origin `irmedia://localhost/...` URLs.
    static func rewriteLocalMediaURLs(_ html: String) -> String {
        guard html.range(of: "src", options: .caseInsensitive) != nil else { return html }
        let pattern = #"(?i)(src\s*=\s*["'])(?!https?:|data:|mailto:)([^"']+)(["'])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return html }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return html }
        var out = html
        for m in matches.reversed() {
            var raw = ns.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = ns.substring(with: m.range(at: 1))
            let suffix = ns.substring(with: m.range(at: 3))

            // Unwrap any previously saved irmedia://local/... or irmedia://abs/... or irmedia://localhost/...
            if raw.lowercased().hasPrefix("irmedia://") {
                if let r = raw.range(of: "://") {
                    let afterScheme = String(raw[r.upperBound...])
                    if let slash = afterScheme.firstIndex(of: "/") {
                        raw = String(afterScheme[afterScheme.index(after: slash)...])
                    }
                }
            }
            raw = raw.removingPercentEncoding ?? raw

            // Strip SuperMemo file:///[PrimaryStorage]...
            let primaryRe = try? NSRegularExpression(pattern: #"(?i)^file:/{2,3}\[PrimaryStorage\]/?"#)
            var isPrimaryStorage = false
            if let pre = primaryRe,
               let pm = pre.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                raw = (raw as NSString).substring(from: pm.range.upperBound)
                isPrimaryStorage = true
            }
            if raw.lowercased().hasPrefix("data:") || raw.lowercased().hasPrefix("http://") || raw.lowercased().hasPrefix("https://") {
                let replacement = "\(prefix)\(raw)\(suffix)"
                if let r = Range(m.range, in: out) {
                    out.replaceSubrange(r, with: replacement)
                }
                continue
            }

            var isAbsolute = false
            if !isPrimaryStorage {
                if raw.lowercased().hasPrefix("file://") {
                    raw = String(raw.dropFirst("file://".count))
                    isAbsolute = true
                }
                while raw.hasPrefix("/") && raw.count >= 3 {
                    let i1 = raw.index(raw.startIndex, offsetBy: 1)
                    let i2 = raw.index(raw.startIndex, offsetBy: 2)
                    if raw[i1].isLetter && raw[i2] == ":" {
                        raw = String(raw.dropFirst(3))
                        isAbsolute = true
                    } else {
                        break
                    }
                }
                if raw.count >= 2 {
                    let i1 = raw.index(raw.startIndex, offsetBy: 1)
                    if raw[raw.startIndex].isLetter && raw[i1] == ":" {
                        raw = String(raw.dropFirst(2))
                        isAbsolute = true
                    }
                }
                if raw.hasPrefix("/Users/") || raw.hasPrefix("Users/") {
                    isAbsolute = true
                }
            }

            while raw.hasPrefix("../") { raw = String(raw.dropFirst(3)) }
            while raw.hasPrefix("./") { raw = String(raw.dropFirst(2)) }

            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
            let bucket = isAbsolute ? "abs" : "local"
            // Same origin as baseURL ("irmedia://localhost/") so WebKit never blocks cross-origin custom scheme!
            let replacement = "\(prefix)irmedia://localhost/\(bucket)/\(encoded)\(suffix)"
            if let r = Range(m.range, in: out) {
                out.replaceSubrange(r, with: replacement)
            }
        }
        return out
    }

    static func typographyUpdateJS(typography: TypographySettings) -> String {
        let themeName: String
        switch typography.theme {
        case .paper:
            themeName = "paper"
        case .dark:
            themeName = "dark"
        case .system:
            themeName = typography.effectiveIsDark ? "system-dark" : "light"
        }
        let fontLit = jsStringLiteral(typography.fontFamily)
        let minH = typography.fillViewportHeight ? "calc(100vh - 24px)" : "\(Int(typography.cardMinHeight))px"
        return """
        (function(){
          var r = document.documentElement;
          r.setAttribute('data-theme', '\(themeName)');
          r.style.setProperty('--ir-font', \(fontLit));
          r.style.setProperty('--ir-size', '\(typography.fontSize)px');
          r.style.setProperty('--ir-lh', '\(typography.lineHeight)');
          r.style.setProperty('--ir-p-gap', '\(typography.paragraphSpacing)em');
          r.style.setProperty('--ir-pad', '\(Int(typography.cardPadding))px');
          r.style.setProperty('--ir-min-h', '\(minH)');
        })();
        """
    }

    static func buildShellHTML(typography: TypographySettings) -> String {
        let initJS = typographyUpdateJS(typography: typography)
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="UTF-8" />
        <style>
        :root, :root[data-theme="light"] {
          --text: #1d1d1f;
          --text-sec: #515154;
          --muted: #86868b;
          --border: rgba(0, 0, 0, 0.09);
          --h1: #1d1d1f;
          --h2: #1d1d1f;
          --h3: #3a3a3c;
          --strong: #111111;
          --accent: #007aff;
          --accent-soft: rgba(0, 122, 255, 0.10);
          --link: #0066cc;
          --cloze-bg: rgba(255, 204, 0, 0.24);
          --cloze-text: #9a3412;
          --cloze-border: rgba(217, 119, 6, 0.45);
          --code-bg: rgba(0, 0, 0, 0.045);
          --float-bg: rgba(28, 28, 30, 0.94);
          --float-text: #ffffff;
          --ir-font: -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', sans-serif;
          --ir-size: 16px;
          --ir-lh: 1.78;
          --ir-p-gap: 0.72em;
          --ir-pad: 16px;
          --ir-min-h: 260px;
        }
        :root[data-theme="system-dark"] {
          --text: #ececec;
          --text-sec: #a1a1a6;
          --muted: #6e6e73;
          --border: rgba(255, 255, 255, 0.11);
          --h1: #f5f5f7;
          --h2: #f5f5f7;
          --h3: #d1d1d6;
          --strong: #ffffff;
          --accent: #0a84ff;
          --accent-soft: rgba(10, 132, 255, 0.16);
          --link: #4da3ff;
          --cloze-bg: rgba(255, 214, 10, 0.18);
          --cloze-text: #ffd60a;
          --cloze-border: rgba(255, 214, 10, 0.42);
          --code-bg: rgba(255, 255, 255, 0.07);
          --float-bg: rgba(44, 44, 46, 0.96);
          --float-text: #f5f5f7;
        }
        :root[data-theme="paper"] {
          --text: #2a221a;
          --text-sec: #594c3d;
          --muted: #847563;
          --border: rgba(78, 58, 34, 0.13);
          --h1: #7a2e1d;
          --h2: #24496e;
          --h3: #2e5d4b;
          --strong: #1c140d;
          --accent: #007aff;
          --accent-soft: rgba(0, 122, 255, 0.10);
          --link: #1f5c99;
          --cloze-bg: #ffe9b3;
          --cloze-text: #b42318;
          --cloze-border: rgba(224, 154, 43, 0.65);
          --code-bg: rgba(78, 58, 34, 0.07);
          --float-bg: rgba(42, 34, 26, 0.95);
          --float-text: #fbf7ee;
        }
        :root[data-theme="dark"] {
          --text: #e7e0d2;
          --text-sec: #b0a695;
          --muted: #7f7668;
          --border: rgba(245, 234, 214, 0.12);
          --h1: #f09a6e;
          --h2: #8ec5fc;
          --h3: #7dd3a7;
          --strong: #fff7e8;
          --accent: #5b9bff;
          --accent-soft: rgba(91, 155, 255, 0.16);
          --link: #80b8ff;
          --cloze-bg: rgba(251, 191, 36, 0.20);
          --cloze-text: #fde047;
          --cloze-border: rgba(251, 191, 36, 0.48);
          --code-bg: rgba(255, 255, 255, 0.06);
          --float-bg: rgba(46, 43, 38, 0.96);
          --float-text: #f7f2e8;
        }
        * { box-sizing: border-box; }
        html, body {
          margin: 0;
          padding: 0;
          background: transparent;
          color: var(--text);
          font-family: var(--ir-font);
          font-size: var(--ir-size);
          line-height: var(--ir-lh);
          -webkit-font-smoothing: antialiased;
        }
        /* Borderless Apple Notes / Bear reading canvas */
        #wrap {
          position: relative;
          background: transparent;
          border: none;
          border-radius: 0;
          padding: var(--ir-pad) 2px 40px 2px;
          min-height: var(--ir-min-h);
        }
        #wrap.editing {
          /* Zero layout shift & no vertical blue bar on edit */
        }
        #corner {
          display: none !important;
        }
        #corner button {
          pointer-events: auto;
          font-family: -apple-system, sans-serif;
          font-size: 11px;
          font-weight: 500;
          border-radius: 6px;
          padding: 3px 8px;
          cursor: pointer;
        }
        #btn-edit {
          opacity: 0;
          background: var(--code-bg);
          color: var(--text-sec);
          border: 1px solid var(--border);
          transition: opacity 0.15s ease;
        }
        #wrap:hover #btn-edit { opacity: 0.85; }
        #btn-edit:hover { opacity: 1 !important; color: var(--text); }
        #wrap.editing #btn-edit { display: none; }
        #btn-done {
          display: none;
          background: var(--accent);
          color: #fff;
          border: none;
        }
        #wrap.editing #btn-done { display: inline-block; }

        #editor {
          outline: none;
          word-wrap: break-word;
          overflow-wrap: anywhere;
        }
        #editor * { max-width: 100%; font-family: inherit !important; }
        #editor font { color: inherit !important; font-size: inherit !important; }
        #editor p { margin: var(--ir-p-gap) 0; }
        #editor h1 { font-size: 1.38em !important; font-weight: 700 !important; color: var(--h1) !important; border-bottom: 1px solid var(--border); padding-bottom: 0.25em; margin: 0.8em 0 0.5em; }
        #editor h2 { font-size: 1.22em !important; font-weight: 650 !important; color: var(--h2) !important; margin: 1.0em 0 0.45em; }
        #editor h3, #editor h4 { font-size: 1.08em !important; font-weight: 650 !important; color: var(--h3) !important; margin: 0.9em 0 0.35em; }
        #editor b, #editor strong { font-weight: 650 !important; color: var(--strong); }
        #editor a { color: var(--link) !important; text-decoration: underline; text-underline-offset: 3px; text-decoration-color: var(--border); }
        #editor a:hover { text-decoration-color: var(--link); }
        #editor blockquote { margin: 1em 0; padding: 4px 0 4px 14px; border-left: 2.5px solid var(--border); color: var(--text-sec); }
        #editor pre, #editor code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace !important; font-size: 0.88em; background: var(--code-bg); border-radius: 5px; }
        #editor code { padding: 1.5px 5px; }
        #editor pre { padding: 12px 14px; overflow-x: auto; }
        #editor img { border-radius: 8px; height: auto; margin: 10px 0; }
        #editor hr { border: none; border-top: 1px solid var(--border); margin: 1.4em 0; }

        .cloze-blank {
          display: inline-block;
          background: var(--cloze-bg) !important;
          color: var(--cloze-text) !important;
          border: 1px solid var(--cloze-border);
          padding: 0 7px;
          margin: 0 2px;
          border-radius: 5px;
          font-weight: 650 !important;
          line-height: 1.45;
        }
        mark.ir-extract, .extract, .Extract, .Highlight {
          background: rgba(10, 132, 255, 0.14) !important;
          color: inherit !important;
          border-bottom: 1.5px solid rgba(10, 132, 255, 0.50);
          padding: 1px 3px;
          border-radius: 3px;
        }
        mark.ir-cloze, .clozed, .Clozed {
          background: rgba(52, 199, 89, 0.16) !important;
          color: inherit !important;
          border-bottom: 1.5px solid rgba(52, 199, 89, 0.55);
          padding: 1px 3px;
          border-radius: 3px;
        }
        .ir-reading-point {
          background: rgba(255, 59, 48, 0.11) !important;
          border-left: 3px solid #ff3b30;
          padding: 2px 6px 2px 7px;
          border-radius: 0 4px 4px 0;
        }
        .ir-reading-point::before { content: "🔖 "; }
        mark.ir-find-hit {
          background: rgba(255, 214, 10, 0.48) !important;
          color: inherit !important;
          border-radius: 3px;
          padding: 0 1px;
        }
        mark.ir-find-hit.active {
          background: #ff9f0a !important;
          color: #111111 !important;
          box-shadow: 0 0 0 1.5px rgba(255, 159, 10, 0.65);
        }
        .sm-ref-tag { display: inline; padding: 1px 6px; border-radius: 4px; font-size: 0.90em; }
        .sm-ref-key { font-weight: 600; margin-right: 4px; color: var(--muted); }
        .sm-ref-title { background: var(--code-bg); color: var(--text) !important; border-left: 2.5px solid var(--accent); padding-left: 7px; font-weight: 600; }
        .sm-ref-source { background: var(--code-bg); color: var(--link) !important; border-left: 2.5px solid var(--link); padding-left: 7px; }
        .sm-ref-meta { color: var(--text-sec) !important; }
        .sm-ref-header { color: var(--muted) !important; font-size: 0.82em; text-transform: uppercase; letter-spacing: 0.03em; padding: 0; }

        #sel-bar {
          position: fixed;
          display: none;
          transform: translateX(-50%);
          z-index: 50;
          gap: 2px;
          padding: 4px 6px;
          background: var(--float-bg);
          color: var(--float-text);
          border-radius: 8px;
          box-shadow: 0 8px 24px rgba(0,0,0,0.22);
          -webkit-backdrop-filter: blur(12px);
        }
        #sel-bar button {
          background: transparent;
          color: var(--float-text);
          border: none;
          padding: 4px 9px;
          border-radius: 5px;
          font-size: 12px;
          font-weight: 500;
          cursor: pointer;
          font-family: -apple-system, sans-serif;
        }
        #sel-bar button:hover { background: rgba(255,255,255,0.16); }
        </style>
        </head>
        <body>
        <div id="wrap">
          <div id="corner">
            <button id="btn-edit" type="button">编辑</button>
            <button id="btn-done" type="button">完成 (Esc)</button>
          </div>
          <div id="editor" contenteditable="false"></div>
        </div>
        <div id="sel-bar">
          <button id="sb-ext" type="button">摘录 ⌥X</button>
          <button id="sb-clz" type="button">挖空 ⌥Z</button>
          <button id="sb-rp" type="button">阅读点</button>
        </div>
        <script>
        (function(){
          const wrap = document.getElementById('wrap');
          const editor = document.getElementById('editor');
          const selBar = document.getElementById('sel-bar');
          const post = (msg) => window.webkit?.messageHandlers?.irBridge?.postMessage(msg);

          let editing = false;
          let isTopic = false;
          let lastSavedRaw = '';
          let lastSelText = '';
          let currentKey = '';

          function escapeRe(s){ return s.replace(/[.*+?^${}()|[\\]\\\\]/g, '\\\\$&'); }

          function formatHTML(raw, highlights){
            const c = document.createElement('div');
            c.innerHTML = raw || '';
            function normText(str){
              return (str || '').replace(/[\\s\\u00A0]+/g, ' ').trim();
            }

            function buildFlatTextMap(root, skipMarks){
              const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
              const segs = [];
              let flat = '';
              let lastWasSpace = true;
              let cur;
              while ((cur = w.nextNode())) {
                if (cur.parentElement?.closest(skipMarks ? 'mark.ir-extract,mark.ir-cloze,script,style' : 'script,style')) continue;
                const raw = cur.nodeValue || '';
                for (let i = 0; i < raw.length; i++) {
                  const ch = raw[i];
                  const isSp = /[\\s\\u00A0]/.test(ch);
                  if (isSp) {
                    if (!lastWasSpace) {
                      segs.push({ node: cur, start: i, end: i + 1 });
                      flat += ' ';
                      lastWasSpace = true;
                    }
                  } else {
                    segs.push({ node: cur, start: i, end: i + 1 });
                    flat += ch;
                    lastWasSpace = false;
                  }
                }
              }
              return { flat, segs };
            }

            function wrapFlatRange(segs, startIdx, endIdx, className, attrs){
              if (startIdx < 0 || endIdx <= startIdx || endIdx > segs.length) return false;
              // Group contiguous offsets per text node
              const groups = [];
              for (let i = startIdx; i < endIdx; i++) {
                const seg = segs[i];
                const last = groups[groups.length - 1];
                if (last && last.node === seg.node) {
                  last.end = seg.end;
                } else {
                  groups.push({ node: seg.node, start: seg.start, end: seg.end });
                }
              }
              for (let gIdx = groups.length - 1; gIdx >= 0; gIdx--) {
                const g = groups[gIdx];
                const v = g.node.nodeValue || '';
                const f = document.createDocumentFragment();
                if (g.start > 0) f.appendChild(document.createTextNode(v.slice(0, g.start)));
                const mk = document.createElement('mark');
                mk.className = className;
                if (attrs) {
                  for (const [ak, av] of Object.entries(attrs)) mk.setAttribute(ak, av);
                }
                mk.textContent = v.slice(g.start, g.end);
                f.appendChild(mk);
                if (g.end < v.length) f.appendChild(document.createTextNode(v.slice(g.end)));
                g.node.parentNode?.replaceChild(f, g.node);
              }
              return true;
            }

            if (highlights && highlights.length) {
              const seen = new Set();
              c.querySelectorAll('mark.ir-extract, mark.ir-cloze').forEach(el => {
                const nt = normText(el.textContent || '');
                if (nt) seen.add(nt);
              });
              for (const h of highlights) {
                const selNorm = normText(h.selected_text || '');
                if (!selNorm || selNorm.length < 2 || seen.has(selNorm)) continue;
                const map = buildFlatTextMap(c, true);
                const idx = map.flat.indexOf(selNorm);
                if (idx >= 0) {
                  const cls = h.child_type === 'item' ? 'ir-cloze' : 'ir-extract';
                  wrapFlatRange(map.segs, idx, idx + selNorm.length, cls, { 'data-child-id': String(h.child_node_id) });
                  seen.add(selNorm);
                }
              }
            }
            const clozeRe = /(\\[[^\\]\\n]{0,40}(?:\\.{1,3}|…)[^\\]\\n]{0,40}\\](?:\\([^)]*\\))?|【[^】\\n]{0,60}】)/g;
            const w1 = document.createTreeWalker(c, NodeFilter.SHOW_TEXT);
            const tns = [];
            let cur;
            while ((cur = w1.nextNode())) {
              if (cur.parentElement?.closest('.cloze-blank,script,style')) continue;
              if (cur.nodeValue && clozeRe.test(cur.nodeValue)) { clozeRe.lastIndex = 0; tns.push(cur); }
            }
            for (const tn of tns) {
              const txt = tn.nodeValue || '';
              const f = document.createDocumentFragment();
              let last = 0; clozeRe.lastIndex = 0; let m;
              while ((m = clozeRe.exec(txt)) !== null) {
                if (m.index > last) f.appendChild(document.createTextNode(txt.slice(last, m.index)));
                const sp = document.createElement('span');
                sp.className = 'cloze-blank';
                sp.setAttribute('data-auto-cloze', '1');
                sp.textContent = m[0];
                f.appendChild(sp);
                last = m.index + m[0].length;
              }
              if (last < txt.length) f.appendChild(document.createTextNode(txt.slice(last)));
              tn.parentNode?.replaceChild(f, tn);
            }
            const refRe = /(^|\\n)(\\s*)(#?SuperMemo Reference:|#?Title:|#?Source:|#?Author:|#?Date:)([^\\n]*)/gi;
            const w2 = document.createTreeWalker(c, NodeFilter.SHOW_TEXT);
            const rns = [];
            while ((cur = w2.nextNode())) {
              if (cur.parentElement?.closest('.sm-ref-tag,.cloze-blank,script,style')) continue;
              if (cur.nodeValue && refRe.test(cur.nodeValue)) { refRe.lastIndex = 0; rns.push(cur); }
            }
            for (const tn of rns) {
              const txt = tn.nodeValue || '';
              const f = document.createDocumentFragment();
              let last = 0; refRe.lastIndex = 0; let m;
              while ((m = refRe.exec(txt)) !== null) {
                if (m.index > last) f.appendChild(document.createTextNode(txt.slice(last, m.index)));
                if (m[1]) f.appendChild(document.createTextNode(m[1]));
                if (m[2]) f.appendChild(document.createTextNode(m[2]));
                const k = m[3], kl = k.toLowerCase();
                const cls = kl.includes('title') ? 'sm-ref-title' : kl.includes('source') ? 'sm-ref-source' : kl.includes('supermemo') ? 'sm-ref-header' : 'sm-ref-meta';
                const sp = document.createElement('span');
                sp.className = 'sm-ref-tag ' + cls;
                sp.setAttribute('data-auto-ref', '1');
                const ks = document.createElement('span'); ks.className = 'sm-ref-key'; ks.textContent = k; sp.appendChild(ks);
                if (m[4]) { const vs = document.createElement('span'); vs.textContent = m[4]; sp.appendChild(vs); }
                f.appendChild(sp);
                last = m.index + m[0].length;
              }
              if (last < txt.length) f.appendChild(document.createTextNode(txt.slice(last)));
              tn.parentNode?.replaceChild(f, tn);
            }
            c.querySelectorAll('img').forEach(im => {
              im.setAttribute('referrerpolicy', 'no-referrer');
            });
            return c.innerHTML;
          }

          function stripAuto(html){
            const c = document.createElement('div');
            c.innerHTML = html || '';
            c.querySelectorAll('mark.ir-find-hit').forEach(el => {
              const p = el.parentNode; if (!p) return;
              while (el.firstChild) p.insertBefore(el.firstChild, el);
              p.removeChild(el);
            });
            c.querySelectorAll('span[data-auto-ref="1"]').forEach(el => el.parentNode?.replaceChild(document.createTextNode(el.textContent||''), el));
            c.querySelectorAll('span[data-auto-cloze="1"]').forEach(el => {
              const p = el.parentNode; if (!p) return;
              while (el.firstChild) p.insertBefore(el.firstChild, el);
              p.removeChild(el);
            });
            return c.innerHTML;
          }

          function enterEdit(clickX, clickY){
            if (editing) return;
            editing = true;
            selBar.style.display = 'none';
            wrap.classList.add('editing');
            editor.contentEditable = 'true';
            editor.focus({ preventScroll: true });
            if (clickX != null && clickY != null && document.caretRangeFromPoint) {
              const r = document.caretRangeFromPoint(clickX, clickY);
              if (r && editor.contains(r.startContainer)) {
                const s = window.getSelection(); s?.removeAllRanges(); s?.addRange(r);
              }
            }
            post({ type: 'editingChanged', editing: true });
          }

          function exitEdit(commit){
            if (!editing) return;
            if (commit) {
              const clean = stripAuto(editor.innerHTML);
              if (clean !== lastSavedRaw) {
                lastSavedRaw = clean;
                post({ type: 'saveHTML', key: currentKey, html: clean });
              }
            }
            editing = false;
            wrap.classList.remove('editing');
            editor.contentEditable = 'false';
            editor.blur();
            window.getSelection()?.removeAllRanges();
            post({ type: 'editingChanged', editing: false });
          }

          window.__irLoadContent = function(key, rawHtml, highlights, topicFlag){
            const changed = key !== currentKey;
            currentKey = key;
            isTopic = !!topicFlag;
            lastSavedRaw = rawHtml || '';
            editor.innerHTML = formatHTML(rawHtml || '', highlights || []);
            selBar.style.display = 'none';
            if (changed) {
              window.scrollTo(0, 0);
              setTimeout(() => {
                const rp = editor.querySelector('.ir-reading-point');
                if (rp) rp.scrollIntoView({ block: 'center', behavior: 'smooth' });
              }, 50);
            }
          };

          window.__irStartEdit = () => enterEdit(null, null);
          window.__irExitEdit = () => exitEdit(true);

          function wrapLiveSelection(kind){
            const s = window.getSelection();
            if (!s || s.rangeCount === 0 || s.isCollapsed) return false;
            const range = s.getRangeAt(0);
            if (!editor.contains(range.commonAncestorContainer)) return false;
            const cls = kind === 'cloze' ? 'ir-cloze' : 'ir-extract';
            const walker = document.createTreeWalker(editor, NodeFilter.SHOW_TEXT);
            const slices = [];
            let cur;
            while ((cur = walker.nextNode())) {
              if (!range.intersectsNode(cur)) continue;
              if (cur.parentElement?.closest('mark.ir-extract,mark.ir-cloze,script,style')) continue;
              const v = cur.nodeValue || '';
              if (!v) continue;
              const st = (cur === range.startContainer) ? range.startOffset : 0;
              const en = (cur === range.endContainer) ? range.endOffset : v.length;
              if (en > st) slices.push({ node: cur, start: st, end: en });
            }
            if (!slices.length) return false;
            for (let i = slices.length - 1; i >= 0; i--) {
              const sl = slices[i];
              const v = sl.node.nodeValue || '';
              const f = document.createDocumentFragment();
              if (sl.start > 0) f.appendChild(document.createTextNode(v.slice(0, sl.start)));
              const mk = document.createElement('mark');
              mk.className = cls;
              mk.setAttribute('data-pending-mark', kind);
              mk.textContent = v.slice(sl.start, sl.end);
              f.appendChild(mk);
              if (sl.end < v.length) f.appendChild(document.createTextNode(v.slice(sl.end)));
              sl.node.parentNode?.replaceChild(f, sl.node);
            }
            s.removeAllRanges();
            const clean = stripAuto(editor.innerHTML);
            if (clean !== lastSavedRaw) {
              lastSavedRaw = clean;
              post({ type: 'saveHTML', key: currentKey, html: clean });
            }
            return true;
          }

          window.__irRequestAction = (kind) => {
            const live = (window.getSelection()?.toString() || '').trim();
            const txt = live || lastSelText;
            selBar.style.display = 'none';
            if (txt && (kind === 'extract' || kind === 'cloze')) {
              wrapLiveSelection(kind);
            }
            post({ type: kind, text: txt });
          };

          window.__irTagPendingMark = (kind, childId) => {
            let changed = false;
            editor.querySelectorAll('mark[data-pending-mark]').forEach(el => {
              el.removeAttribute('data-pending-mark');
              el.setAttribute('data-child-id', String(childId));
              changed = true;
            });
            if (changed) {
              const clean = stripAuto(editor.innerHTML);
              if (clean !== lastSavedRaw) {
                lastSavedRaw = clean;
                post({ type: 'saveHTML', key: currentKey, html: clean });
              }
            }
          };

          // --- In-Page Find (Cmd+F) ---
          let findHits = [];
          let findIndex = -1;

          function clearFindMarks(){
            editor.querySelectorAll('mark.ir-find-hit').forEach(el => {
              const p = el.parentNode; if (!p) return;
              while (el.firstChild) p.insertBefore(el.firstChild, el);
              p.removeChild(el);
            });
            editor.normalize();
            findHits = [];
            findIndex = -1;
          }

          function activateFindHit(idx){
            if (!findHits.length) {
              post({ type: 'findResult', current: 0, total: 0 });
              return;
            }
            findHits.forEach(el => el.classList.remove('active'));
            findIndex = ((idx % findHits.length) + findHits.length) % findHits.length;
            const el = findHits[findIndex];
            el.classList.add('active');
            el.scrollIntoView({ block: 'center', behavior: 'smooth' });
            post({ type: 'findResult', current: findIndex + 1, total: findHits.length });
          }

          window.__irClearFind = () => {
            clearFindMarks();
            post({ type: 'findResult', current: 0, total: 0 });
          };

          window.__irFind = (query) => {
            clearFindMarks();
            const q = (query || '').trim();
            if (!q) {
              post({ type: 'findResult', current: 0, total: 0 });
              return;
            }
            const qLower = q.toLowerCase();
            const walker = document.createTreeWalker(editor, NodeFilter.SHOW_TEXT);
            const nodes = [];
            let cur;
            while ((cur = walker.nextNode())) {
              if (cur.parentElement?.closest('script,style')) continue;
              if (cur.nodeValue && cur.nodeValue.toLowerCase().includes(qLower)) nodes.push(cur);
            }
            for (const tn of nodes) {
              const raw = tn.nodeValue || '';
              const low = raw.toLowerCase();
              const f = document.createDocumentFragment();
              let pos = 0;
              while (true) {
                const idx = low.indexOf(qLower, pos);
                if (idx < 0) break;
                if (idx > pos) f.appendChild(document.createTextNode(raw.slice(pos, idx)));
                const mk = document.createElement('mark');
                mk.className = 'ir-find-hit';
                mk.textContent = raw.slice(idx, idx + q.length);
                f.appendChild(mk);
                findHits.push(mk);
                pos = idx + q.length;
              }
              if (pos < raw.length) f.appendChild(document.createTextNode(raw.slice(pos)));
              tn.parentNode?.replaceChild(f, tn);
            }
            activateFindHit(0);
          };

          window.__irFindStep = (delta) => {
            if (!findHits.length) return;
            activateFindHit(findIndex + delta);
          };

          window.__irJumpReadingPoint = () => {
            const rp = editor.querySelector('.ir-reading-point');
            if (rp) rp.scrollIntoView({ block: 'center', behavior: 'smooth' });
          };

          window.__irSetReadingPoint = () => {
            const clean = stripAuto(editor.innerHTML);
            const c = document.createElement('div');
            c.innerHTML = clean;
            c.querySelectorAll('span.ir-reading-point').forEach(el => {
              const p = el.parentNode; if (!p) return;
              while (el.firstChild) p.insertBefore(el.firstChild, el);
              p.removeChild(el);
            });
            const sel = (window.getSelection()?.toString() || '').trim() || lastSelText;
            if (!sel) return;
            const re = new RegExp(escapeRe(sel));
            const w = document.createTreeWalker(c, NodeFilter.SHOW_TEXT);
            let cur;
            while ((cur = w.nextNode())) {
              const v = cur.nodeValue || '';
              const m = re.exec(v);
              if (m) {
                const f = document.createDocumentFragment();
                if (m.index > 0) f.appendChild(document.createTextNode(v.slice(0, m.index)));
                const sp = document.createElement('span');
                sp.className = 'ir-reading-point';
                sp.textContent = m[0];
                f.appendChild(sp);
                if (m.index + m[0].length < v.length) f.appendChild(document.createTextNode(v.slice(m.index + m[0].length)));
                cur.parentNode?.replaceChild(f, cur);
                break;
              }
            }
            const out = c.innerHTML;
            lastSavedRaw = out;
            editor.innerHTML = formatHTML(out, []);
            selBar.style.display = 'none';
            window.getSelection()?.removeAllRanges();
            post({ type: 'saveHTML', key: currentKey, html: out });
          };

          document.getElementById('btn-edit').addEventListener('click', (e) => { e.stopPropagation(); enterEdit(null, null); });
          document.getElementById('btn-done').addEventListener('mousedown', (e) => { e.preventDefault(); exitEdit(true); });
          editor.addEventListener('dblclick', (e) => { if (!editing) enterEdit(e.clientX, e.clientY); });
          editor.addEventListener('blur', () => { if (editing) exitEdit(true); });
          editor.addEventListener('keydown', (e) => {
            if (!editing) return;
            if (e.code === 'Escape') { e.preventDefault(); exitEdit(true); }
            else if ((e.metaKey || e.ctrlKey) && e.code === 'KeyS') {
              e.preventDefault();
              const clean = stripAuto(editor.innerHTML);
              if (clean !== lastSavedRaw) { lastSavedRaw = clean; post({ type: 'saveHTML', key: currentKey, html: clean }); }
            }
          });
          editor.addEventListener('click', (e) => {
            if (editing) return;
            const mk = e.target?.closest?.('mark[data-child-id]');
            if (mk && (e.metaKey || e.ctrlKey)) {
              const cid = Number(mk.getAttribute('data-child-id'));
              if (cid > 0) { e.preventDefault(); post({ type: 'jumpChild', childId: cid }); }
            }
          });

          function updateSelBar(){
            if (editing || !isTopic) { selBar.style.display = 'none'; return; }
            const s = window.getSelection();
            const txt = (s?.toString() || '').trim();
            if (!s || s.rangeCount === 0 || !txt) { selBar.style.display = 'none'; return; }
            if (txt !== lastSelText) {
              lastSelText = txt;
              post({ type: 'selectionChanged', text: txt });
            }
            const rect = s.getRangeAt(0).getBoundingClientRect();
            if (rect.width > 0 || rect.height > 0) {
              selBar.style.display = 'flex';
              selBar.style.left = Math.max(110, Math.min(window.innerWidth - 110, rect.left + rect.width / 2)) + 'px';
              selBar.style.top = Math.max(8, rect.top - 38) + 'px';
            }
          }
          document.addEventListener('selectionchange', updateSelBar);
          window.addEventListener('mouseup', updateSelBar);
          selBar.addEventListener('mousedown', (e) => e.preventDefault());
          document.getElementById('sb-ext').addEventListener('click', () => window.__irRequestAction('extract'));
          document.getElementById('sb-clz').addEventListener('click', () => window.__irRequestAction('cloze'));
          document.getElementById('sb-rp').addEventListener('click', () => window.__irSetReadingPoint());

          \(initJS)
          post({ type: 'ready' });
        })();
        </script>
        </body>
        </html>
        """
    }
}

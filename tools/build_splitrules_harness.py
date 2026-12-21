#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把真实的 clash_main_panel.htm 渲染成可交互的离线测试页（分流规则页签）。

- 不是手写副本：从模板里抽 CSS / 标记 / 内联脚本，套上 mock 的 window.XHR 与
  window.ssrClashUI，打开「分流规则」页签后跟线上完全同一套 JS 在跑。
- 供 tools/split_rules_test.js（jsdom 交互测试）和 Chrome 截图预览共用。

用法：
    python3 tools/build_splitrules_harness.py            # -> out/splitrules-harness.html
    python3 tools/build_splitrules_harness.py --dark     # -> out/splitrules-harness-dark.html
"""
import argparse
import json
import os
import re

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VIEWS = os.path.join(REPO, "luasrc", "view", "shadowsocksr")
UI_TPL = os.path.join(VIEWS, "clash_groups_ui.htm")
PANEL_TPL = os.path.join(VIEWS, "clash_main_panel.htm")
PO_FILE = os.path.join(REPO, "po", "zh_Hans", "ssr-plus.po")

STYLE = re.compile(r"<style[^>]*>(.*?)</style>", re.S)
LUA_TAG = re.compile(r"<%([=+:#-]?)(.*?)%>", re.S)

POLICIES = ["DIRECT", "GLOBAL", "HK", "Proxies", "REJECT", "♻️ 自动选优"]
MANUAL_RULES = "DOMAIN-SUFFIX,manual.example,HK\nDOMAIN-KEYWORD,ads-,REJECT\n"
MOCK_RULES = [
    {"name": "YouTube", "source": "preset", "service": "youtube", "match": "GEOSITE",
     "values": ["youtube"], "policy": "♻️ 自动选优", "enabled": True},
    {"name": "Telegram", "source": "preset", "service": "telegram", "match": "GEOSITE",
     "values": ["telegram"], "policy": "HK", "enabled": True},
    {"name": "AI Services (Non-Mainland China)", "source": "preset", "service": "ai_noncn",
     "match": "GEOSITE", "values": ["category-ai-!cn"], "policy": "Proxies", "enabled": False},
    {"name": "PikPak", "source": "custom", "match": "DOMAIN-SUFFIX",
     "values": ["mypikpak.com", "pikpak.io", "pikpak.site"], "policy": "DIRECT", "enabled": True},
    {"name": "Cloudflare", "source": "preset", "service": "cloudflare", "match": "GEOSITE",
     "values": ["cloudflare"], "policy": "♻️ 自动选优", "enabled": True},
]


def load_zh():
    """从 po/zh_Hans 取活跃翻译（#~ 废弃条目跳过）。"""
    zh = {}
    text = open(PO_FILE, encoding="utf-8").read()
    for block in re.split(r"\n\s*\n", text):
        lines = [ln for ln in block.splitlines() if ln and not ln.startswith("#~")]
        msgid = msgstr = None
        for ln in lines:
            if ln.startswith("msgid "):
                msgid = ln[6:].strip().strip('"')
            elif ln.startswith("msgstr "):
                msgstr = ln[7:].strip().strip('"')
        if msgid is not None and msgstr:
            zh[msgid] = msgstr
    return zh


def extract_ui_css():
    src = open(UI_TPL, encoding="utf-8").read()
    src = re.sub(r"<%.*?%>", "", src, flags=re.S)
    return "\n".join(STYLE.findall(src))


def render_panel(zh):
    src = open(PANEL_TPL, encoding="utf-8").read()
    start = src.index('<div id="ssr-clash-main-panel-wrap">')
    body = src[start:]
    body = body.replace("<%+shadowsocksr/component%>", "")
    body = body.replace("<%+shadowsocksr/clash_groups_ui%>", "")
    body = body.replace("<%+cbi/valuefooter%>", "")

    body = re.sub(
        r"<%\s*for sid, _ in pairs\(clash_nodes\).*?<%\s*end\s*-?%>",
        '"demo": true,',
        body,
        flags=re.S,
    )

    def build_url(m):
        parts = re.findall(r'"([^"]*)"', m.group(1))
        return "admin/services/shadowsocksr/" + (parts[-1] if parts else "")

    body = re.sub(r"<%=\s*luci\.dispatcher\.build_url\((.*?)\)\s*%>", build_url, body, flags=re.S)
    body = body.replace("<%=current_sid%>", "demo")

    def expr(m):
        inner = m.group(2).strip()
        if "luci.dispatcher.build_url" in inner:
            parts = re.findall(r'"([^"]*)"', inner)
            return "admin/services/shadowsocksr/" + (parts[-1] if parts else "")
        return ""

    body = LUA_TAG.sub(lambda m: expr(m) if m.group(1) == "=" else m.group(0), body)

    def lua_chunk(m):
        prefix, inner = m.group(1), m.group(2)
        if prefix == ":":
            return zh.get(inner.strip(), inner.strip())
        return ""

    body = LUA_TAG.sub(lua_chunk, body)
    if "<%" in body:
        leftovers = re.findall(r"<%.*?%>", body, flags=re.S)
        raise SystemExit("unhandled Lua tags: %r" % leftovers[:5])
    return body


STUBS = """
<script type="text/javascript">
window.__xhrLog = [];
window.__mockPolicies = %s;
window.__mockManual = %s;
window.__mockRules = %s;
window.XHR = {
  get: function(url, data, cb) {
    window.__xhrLog.push({ method: 'GET', url: url, data: data });
    var payload = { active: true, sid: (data && data.sid) || 'demo', policies: window.__mockPolicies, rules: window.__mockManual, split_rules: window.__mockRules };
    setTimeout(function() { cb({ status: 200 }, payload); }, 0);
  },
  post: function(url, data, cb) {
    window.__xhrLog.push({ method: 'POST', url: url, data: data });
    var payload;
    if (String(url).indexOf('clash_split_rules_save') >= 0) {
      var rules = [];
      try { rules = JSON.parse((data && data.rules) || '[]'); } catch (e) {}
      window.__lastSavePayload = rules;
      window.__saveCount = (window.__saveCount || 0) + 1;
      var injected = 0;
      (rules || []).forEach(function(r) {
        if (r && r.enabled) injected += (r.values && r.values.length) || 1;
      });
      payload = { success: true, restarted: false, injected: injected, skipped: 0, rules: rules };
    } else {
      payload = { success: true, restarted: false, injected: 2, skipped: 0 };
    }
    setTimeout(function() { cb({ status: 200 }, payload); }, 0);
  }
};
window.ssrClashUI = {
  create: function(opts) {
    return {
      status: function(text, tone) {
        if (opts && opts.statusEl) opts.statusEl.textContent = text || '';
        window.__panelStatus = text || '';
        window.__panelTone = tone || 'idle';
      },
      setSid: function() {},
      load: function() {}
    };
  }
};
</script>
""" % (
    json.dumps(POLICIES, ensure_ascii=False),
    json.dumps(MANUAL_RULES, ensure_ascii=False),
    json.dumps(MOCK_RULES, ensure_ascii=False),
)

BOOT = """
<script type="text/javascript">
window.__splitHarnessBoot = function() {
  var nav = document.querySelector('#ssr-clash-nav .scui-nav-item[data-mode="splitrules"]');
  if (nav) nav.click();
};
if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', function() { setTimeout(window.__splitHarnessBoot, 0); });
} else {
  setTimeout(window.__splitHarnessBoot, 0);
}
</script>
"""

HARNESS_CSS = """
html, body { margin: 0; }
body {
  padding: 24px;
  background: #edeff4;
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC",
    "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
}
html[data-darkmode="true"] body { background: #090b10; }
#ssr-clash-main-buttons, #ssr-clash-modal-mask { display: none !important; }
#ssr-clash-modal {
  display: block !important;
  position: static !important;
  transform: none !important;
  width: auto !important;
  max-width: 1080px;
  margin: 0 auto;
  max-height: none !important;
  overflow: visible !important;
}
"""


def build(dark=False, theme_css=None):
    zh = load_zh()
    ui_css = extract_ui_css()
    body = render_panel(zh)
    html_attr = ' data-darkmode="true"' if dark else ""
    theme_block = ""
    if theme_css:
        theme_block = ('<style type="text/css">/* LuCI cascade.css */\n' + theme_css + '\n</style>\n')
    return f"""<!DOCTYPE html>
<html{html_attr}>
<head>
<meta charset="utf-8" />
<title>分流规则 · harness</title>
{theme_block}<style type="text/css">
{ui_css}
</style>
<style type="text/css">
{HARNESS_CSS}
</style>
{STUBS}
</head>
<body>
{body}
{BOOT}
</body>
</html>
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(REPO, "out", "splitrules-harness.html"))
    ap.add_argument("--dark", action="store_true")
    ap.add_argument("--theme-css", default=os.path.join(REPO, "out", "theme", "bootstrap-cascade.css"))
    args = ap.parse_args()
    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    theme_css = None
    if args.theme_css and os.path.exists(args.theme_css):
        theme_css = open(args.theme_css, encoding="utf-8", errors="replace").read()
    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write(build(args.dark, theme_css))
    print("已生成", args.out)


if __name__ == "__main__":
    main()

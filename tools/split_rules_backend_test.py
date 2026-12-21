#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""分流规则后端逻辑测试（Lua 5.1 via lupa）。

直接加载真实的 luasrc/controller/shadowsocksr.lua（stub 掉 luci / nixio / uci），
覆盖：sanitize 规整、split_rules.json/.conf 写出、停用不落盘、手动规则互不影响、
旧版 neo service split 标记段迁移、clash_yaml.lua 先读分流规则再去重注入。

用法：
    uv run --with lupa python3 tools/split_rules_backend_test.py
"""
import json
import os
import sys

from lupa.lua51 import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CTRL = os.path.join(REPO, "luasrc", "controller", "shadowsocksr.lua")
YAML = os.path.join(REPO, "root", "usr", "share", "shadowsocksr", "clash_yaml.lua")

STATE = "/etc/ssrplus/split_rules.json"
CONF = "/etc/ssrplus/split_rules.conf"
MANUAL = "/etc/ssrplus/custom_rules.conf"

files = {}
form = {}
captured = {"json": None, "status": None}
LUA_RT = [None]


def to_lua(v):
    """Python list/dict -> Lua table（lupa 不自动转换容器返回值）。"""
    lua = LUA_RT[0]
    if isinstance(v, dict):
        t = lua.table()
        for k, val in v.items():
            t[k] = to_lua(val)
        return t
    if isinstance(v, (list, tuple)):
        return lua.table_from([to_lua(x) for x in v])
    return v


def lua_to_py(v):
    if hasattr(v, "keys") and hasattr(v, "items"):
        keys = list(v.keys())
        if not keys:
            return []
        nums = [k for k in keys if isinstance(k, (int, float)) and int(k) == k]
        if len(nums) == len(keys) and sorted(int(k) for k in nums) == list(range(1, len(keys) + 1)):
            return [lua_to_py(v[i]) for i in range(1, len(keys) + 1)]
        return {str(k): lua_to_py(val) for k, val in v.items()}
    return v


def py_to_lua(lua, val):
    """Python list/dict -> Lua table (lupa 自动转换即可，显式写更可控)。"""
    return val


def fs_read(path):
    return files.get(path)


def fs_write(path, data):
    files[path] = data
    return True


def fs_access(path):
    return path in files


def py_exec(cmd):
    cmd = str(cmd)
    if "GET" in cmd and "/proxies" in cmd:
        body = {
            "proxies": {
                "♻️ 自动选优": {"all": ["节点A", "节点B"]},
                "HK": {"all": ["节点A", "节点B"]},
                "DIRECT": {"name": "DIRECT"},
            }
        }
        return json.dumps(body, ensure_ascii=False) + "\n__CURL_STATUS__:200"
    if "PUT" in cmd and "/configs" in cmd:
        return '{"ok":true}\n__CURL_STATUS__:204'
    if " merge " in cmd:
        return (
            "filled_groups=1 stripped_script_rules=0 injected_custom=0 custom_empty=0 "
            "custom_rules=3 custom_rules_skipped=0\n"
        )
    return ""


def py_call(cmd):
    return 0


def form_get(key):
    return form.get(key)


def write_json(tbl):
    captured["json"] = lua_to_py(tbl)


def status(code, msg):
    captured["status"] = (code, msg)


def json_parse(text):
    return to_lua(json.loads(text))


def json_stringify(tbl):
    return json.dumps(lua_to_py(tbl), ensure_ascii=False)


LUA_PRELUDE = r"""
nixio = {
  fs = {
    readfile = function(path) return py_read(path) end,
    writefile = function(path, data) py_write(path, data); return true end,
    access = function(path) return py_access(path) end,
    mkdirr = function() return true end,
  }
}

local uci_stub = {
  get = function(self, conf, sid, opt)
    if opt == nil then
      if conf == "shadowsocksr" and sid == "cfg01" then return "servers" end
      return nil
    end
    if conf == "shadowsocksr" and sid == "cfg01" and opt == "type" then return "clash" end
    return nil
  end,
  get_first = function(self, conf, stype, opt)
    if conf == "shadowsocksr" and stype == "global" and opt == "global_server" then return "cfg01" end
    return nil
  end,
  foreach = function() return nil end,
  get_all = function() return {} end,
  set = function() end,
  commit = function() end,
  delete = function() end,
  section = function() return {} end,
}
json = {
  parse = function(text) return py_json_parse(text) end,
  stringify = function(tbl) return py_json_stringify(tbl) end,
}
luci = {
  util = {
    shellquote = function(s) return "'" .. tostring(s) .. "'" end,
    trim = function(s) return (tostring(s):gsub("^%s+", ""):gsub("%s+$", "")) end,
  },
  template = {},
  sys = {
    exec = function(cmd) return py_exec(cmd) end,
    call = function(cmd) return py_call(cmd) end,
  },
  i18n = { translate = function(s) return s end },
  cbi = { datatypes = {} },
  model = { uci = { cursor = function() return uci_stub end } },
  http = {
    formvalue = function(k) return py_form(k) end,
    prepare_content = function() end,
    write_json = function(tbl) py_write_json(tbl) end,
    status = function(c, m) py_status(c, m) end,
    redirect = function() end,
  },
}
package.loaded["nixio"] = nixio
package.loaded["nixio.fs"] = nixio.fs
package.loaded["luci.util"] = luci.util
package.loaded["luci.template"] = luci.template
package.loaded["luci.sys"] = luci.sys
package.loaded["luci.i18n"] = luci.i18n
package.loaded["luci.cbi.datatypes"] = luci.cbi.datatypes
package.loaded["luci.jsonc"] = json
package.loaded["luci.model.uci"] = luci.model.uci
"""


def make_runtime():
    lua = LuaRuntime(unpack_returned_tuples=True)
    LUA_RT[0] = lua
    g = lua.globals()
    g.py_read = fs_read
    g.py_write = fs_write
    g.py_access = fs_access
    g.py_exec = py_exec
    g.py_call = py_call
    g.py_form = form_get
    g.py_write_json = write_json
    g.py_status = status
    g.py_json_parse = json_parse
    g.py_json_stringify = json_stringify
    lua.execute(LUA_PRELUDE)
    return lua


def load_controller(lua):
    src = open(CTRL, encoding="utf-8").read()
    lua.execute(src)
    return lua.eval("luci.controller.shadowsocksr")


failed = 0


def check(cond, msg):
    global failed
    if cond:
        print("  PASS " + msg)
    else:
        failed += 1
        print("  FAIL " + msg)


def call(mod, fn):
    captured["json"] = None
    captured["status"] = None
    mod[fn]()
    return captured["json"]


lua = make_runtime()
mod = load_controller(lua)

print("[1] 初始 GET clang_custom_rules")
files.clear()
form.clear()
form["sid"] = "cfg01"
res = call(mod, "clash_custom_rules")
check(res and res.get("active") is True and res.get("sid") == "cfg01", "返回 active / sid")
check(res.get("policies") == ["DIRECT", "HK", "REJECT", "♻️ 自动选优"], "策略列表来自运行时代理组+DIRECT/REJECT: %s" % res.get("policies"))
check(len(res.get("split_rules") or []) == 0, "无状态文件时 split_rules 为空")
check(res.get("rules") == "", "无手写规则时 rules 为空")

print("[2] 保存分流规则：规整 / 停用不落盘 / 自定义类型")
payload = [
    {"name": "YouTube", "source": "preset", "service": "youtube", "match": "GEOSITE",
     "values": ["youtube"], "policy": "♻️ 自动选优", "enabled": True},
    {"name": "Telegram", "source": "preset", "service": "telegram", "policy": "HK", "enabled": False},
    {"name": "PikPak", "source": "custom", "match": "domain-suffix",
     "values": [" mypikpak.com ", "pikpak.io", "", "bad,value"], "policy": "HK", "enabled": True},
    {"name": "MyIP", "source": "custom", "match": "IP-CIDR",
     "values": ["1.2.3.0/24", "2001:db8::/32", "not-an-ip"], "policy": "Proxies", "enabled": True},
    {"name": "Mixed", "source": "custom", "match": "GEOSITE",
     "values": ["category-ai-!cn", "bad tag", "x,y"], "policy": "DIRECT", "enabled": True},
    {"name": "Broken", "source": "custom", "match": "DOMAIN", "values": ["ok.com"], "policy": "", "enabled": True},
    {"name": "UnknownPreset", "source": "preset", "service": "nonexistent", "policy": "HK", "enabled": True},
    {"name": "BadType", "source": "custom", "match": "HACK", "values": ["x.com"], "policy": "HK", "enabled": True},
    {"name": "Disabled", "source": "custom", "match": "DOMAIN-SUFFIX",
     "values": ["off.example"], "policy": "HK", "enabled": False},
]
form["rules"] = json.dumps(payload, ensure_ascii=False)
res = call(mod, "clash_split_rules_save")
check(res.get("success") is True and res.get("restarted") is False, "保存成功并热重载")
check(captured["status"] is None, "没有触发错误状态码")
rules = res.get("rules") or []
check([r["name"] for r in rules] == ["YouTube", "Telegram", "PikPak", "MyIP", "Mixed", "Disabled"],
      "规整后保留 6 条并按顺序: %s" % [r["name"] for r in rules])
check(rules[0]["match"] == "GEOSITE" and rules[0]["values"] == ["youtube"] and rules[0]["enabled"] is True,
      "预设 YouTube 规范化为 GEOSITE,youtube 且启用")
check(rules[1]["enabled"] is False, "Telegram 保留停用标记")
check(rules[2]["match"] == "DOMAIN-SUFFIX" and rules[2]["values"] == ["mypikpak.com", "pikpak.io"],
      "自定义类型转大写、值去空白并过滤含逗号项: %s" % rules[2]["values"])
check(rules[3]["match"] == "IP-CIDR" and rules[3]["values"] == ["1.2.3.0/24", "2001:db8::/32"],
      "IP 段过滤非法项、保留 IPv6: %s" % rules[3]["values"])
check(rules[4]["values"] == ["category-ai-!cn"], "GEOSITE 自定义过滤含空格/逗号项")
check(rules[5]["enabled"] is False, "自定义停用规则保留在状态里")

state = json.loads(files.get(STATE, "{}"))
check(state.get("version") == 1 and len(state.get("rules", [])) == 6, "split_rules.json 写入 6 条结构化规则")
conf_lines = [ln for ln in files.get(CONF, "").splitlines() if ln and not ln.startswith("#")]
expected_lines = [
    "GEOSITE,youtube,♻️ 自动选优",
    "DOMAIN-SUFFIX,mypikpak.com,HK",
    "DOMAIN-SUFFIX,pikpak.io,HK",
    "IP-CIDR,1.2.3.0/24,Proxies,no-resolve",
    "IP-CIDR6,2001:db8::/32,Proxies,no-resolve",
    "GEOSITE,category-ai-!cn,DIRECT",
]
check(conf_lines == expected_lines, "split_rules.conf 按顺序生成且跳过停用规则:\n    " + "\n    ".join(conf_lines))

print("[3] 手写规则保存不影响分流规则")
form.clear()
form["sid"] = "cfg01"
form["rules"] = "DOMAIN-SUFFIX,manual.example,HK\r\nDOMAIN-KEYWORD,ads-,REJECT\r\n"
res = call(mod, "clash_custom_rules_save")
check(res.get("success") is True, "手写规则保存成功")
check(files.get(MANUAL) == "DOMAIN-SUFFIX,manual.example,HK\nDOMAIN-KEYWORD,ads-,REJECT\n",
      "custom_rules.conf 去掉 CR 并规范化末尾换行")
res = call(mod, "clash_custom_rules")
check(res.get("rules") == "DOMAIN-SUFFIX,manual.example,HK\nDOMAIN-KEYWORD,ads-,REJECT\n", "GET 返回手写规则")
check([r["name"] for r in res.get("split_rules")] == ["YouTube", "Telegram", "PikPak", "MyIP", "Mixed", "Disabled"],
      "GET 返回的分流规则未被手写保存影响")

print("[4] 旧版 neo service split 标记段迁移")
files.clear()
files[MANUAL] = (
    "DOMAIN-SUFFIX,manual.example,HK\n"
    "# --- neo service split ---\n"
    "GEOSITE,youtube,♻️ 自动选优\n"
    "GEOSITE,twitter,HK\n"
    "# ==== end neo service split ====\n"
    "DOMAIN-KEYWORD,ads-,REJECT\n"
)
form.clear()
form["sid"] = "cfg01"
res = call(mod, "clash_custom_rules")
migrated = res.get("split_rules") or []
check([(r["service"], r["policy"]) for r in migrated] == [("youtube", "♻️ 自动选优"), ("twitter", "HK")],
      "旧标记段迁移成 2 条内置分流规则: %s" % [(r.get("service"), r.get("policy")) for r in migrated])
check(files.get(MANUAL) == "DOMAIN-SUFFIX,manual.example,HK\nDOMAIN-KEYWORD,ads-,REJECT\n",
      "手写文件里的旧标记段被摘掉，其他行保留")
check(STATE in files and CONF in files, "迁移同时写出 split_rules.json / split_rules.conf")
check([ln for ln in files[CONF].splitlines() if ln and not ln.startswith("#")] ==
      ["GEOSITE,youtube,♻️ 自动选优", "GEOSITE,twitter,HK"], "迁移后的 split_rules.conf 内容正确")
res2 = call(mod, "clash_custom_rules")
check([(r["service"], r["policy"]) for r in res2.get("split_rules")] == [("youtube", "♻️ 自动选优"), ("twitter", "HK")],
      "再次 GET 幂等，不重复迁移")
check(res2.get("rules") == "DOMAIN-SUFFIX,manual.example,HK\nDOMAIN-KEYWORD,ads-,REJECT\n", "再次 GET 手写规则不变")

print("[5] clash_yaml.lua：先读分流规则再去重注入")
files[MANUAL] = (
    "DOMAIN-SUFFIX,manual.example,HK\n"
    "GEOSITE,youtube,♻️ 自动选优\n"
    "DOMAIN-KEYWORD,ads-,REJECT\n"
)
lua2 = LuaRuntime(unpack_returned_tuples=True)
g2 = lua2.globals()
g2.py_read = fs_read

lua2.execute(r"""
nixio = { fs = { readfile = function(p) return py_read(p) end } }
local fs = nixio.fs
package.loaded["nixio"] = nixio
package.loaded["nixio.fs"] = nixio.fs
package.loaded["luci.model.uci"] = { cursor = function() return {
  get = function() return nil end, get_first = function() return nil end,
  foreach = function() end, get_all = function() return {} end,
  set = function() end, commit = function() end,
} end }
package.loaded["luci.jsonc"] = { parse = function() return nil end }
package.loaded["lyaml"] = {}
""")
yaml_src = open(YAML, encoding="utf-8").read()
if yaml_src.startswith("#!"):
    yaml_src = yaml_src.split("\n", 1)[1]
cut = yaml_src.index("local action = arg[1]")
yaml_src = yaml_src[:cut] + "\nreturn { read_custom_rule_lines = read_custom_rule_lines, inject_custom_rules = inject_custom_rules }\n"
ymod = lua2.execute(yaml_src)
lines = lua_to_py(ymod.read_custom_rule_lines())
check(lines == [
    "GEOSITE,youtube,♻️ 自动选优",
    "GEOSITE,twitter,HK",
    "DOMAIN-SUFFIX,manual.example,HK",
    "DOMAIN-KEYWORD,ads-,REJECT",
], "split_rules.conf 优先、手写规则紧随、重复行去重: %s" % lines)

doc = lua2.eval("""{
  proxies = {},
  ["proxy-groups"] = {
    { name = "♻️ 自动选优", all = {} },
    { name = "HK", all = {} },
  },
  rules = { "GEOSITE,youtube,♻️ 自动选优", "DOMAIN-KEYWORD,ads-,REJECT", "MATCH,♻️ 自动选优" },
}""")
injected, skipped = ymod.inject_custom_rules(doc)
check(injected == 4 and skipped == 0, "4 条自定义/分流规则全部注入，0 跳过: injected=%s skipped=%s" % (injected, skipped))
result_rules = lua_to_py(doc.rules)
check(result_rules == [
    "GEOSITE,youtube,♻️ 自动选优",
    "GEOSITE,twitter,HK",
    "DOMAIN-SUFFIX,manual.example,HK",
    "DOMAIN-KEYWORD,ads-,REJECT",
    "MATCH,♻️ 自动选优",
], "注入后 rules 顺序正确且与订阅重复项只保留一份: %s" % result_rules)

print()
if failed:
    print("%d 项失败" % failed)
    sys.exit(1)
print("全部通过")

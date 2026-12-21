-- Copyright (C) 2017 yushi studio <ywb94@qq.com>
-- Licensed to the public under the GNU General Public License v3.
module("luci.controller.shadowsocksr", package.seeall)
require "nixio"
require "nixio.fs"
require "luci.util"
require "luci.template"
require "luci.sys"
local i18n = require "luci.i18n"
local datatypes = require "luci.cbi.datatypes"
local json = require "luci.jsonc"
local uci = require "luci.model.uci".cursor()
local translate = i18n.translate

local CLASH_API_PORT = "16756"
local COMPONENT_HELPER = "/usr/share/shadowsocksr/update_components.sh"
local SERVER_DETECT_CACHE = "/tmp/ssrplus_server_detect.json"
local SERVER_DETECT_LOCK = "/tmp/ssrplus_server_detect.lock"
local CLASH_RULES_DIR = "/etc/ssrplus/clash"
local CLASH_WORKDIR_ROOT = "/var/etc/ssrplus/clash-"
local CUSTOM_GROUPS_FILE = "/etc/ssrplus/custom_groups.conf"
local CUSTOM_RULES_FILE = "/etc/ssrplus/custom_rules.conf"
local CLASH_YAML_HELPER = "/usr/share/shadowsocksr/clash_yaml.lua"

-- 不是真节点，面板里不该当成可选出口
local NON_NODE_NAMES = {
	DIRECT = true, REJECT = true, ["REJECT-DROP"] = true, PASS = true,
	["PASS-RULE"] = true, GLOBAL = true, COMPATIBLE = true
}

-- 订阅里的「伪节点」：显示剩余流量 / 到期时间，本地秒回，混进去必被选中
local INFO_NODE_PATTERNS = {
	"^traffic[%s:：]", "^expire[%s:：]", "^剩余流量", "^到期",
	"^套餐", "^官网", "^公告", "^tg群"
}

local function is_info_node(name)
	local lower = tostring(name):lower()
	for _, pattern in ipairs(INFO_NODE_PATTERNS) do
		if lower:find(pattern) then
			return true
		end
	end
	return false
end

local SUPPORTED_COMPONENTS = {
	mainprogram = true,
	xray = true,
	mihomo = true
}
local SUPPORTED_GEO_COMPONENTS = {
	{ name = "country_mmdb", require = nil },
	{ name = "geosite", require = "/etc/openclash" },
	{ name = "v2ray_geoip", require = nil },
	{ name = "v2ray_geosite", require = nil }
}

local function trim(value)
	return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function parse_nonnegative_int(value)
	local number = tonumber(value)
	if not number then
		return nil
	end
	number = math.floor(number)
	if number < 0 then
		return nil
	end
	return number
end

local function sanitize_mac(value)
	value = trim(value):upper():gsub("-", ":")
	if value:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
		return value
	end
	return ""
end

local function normalize_client_ip(value)
	value = trim(value)
	if value == "" then
		return ""
	end
	if datatypes.cidr4(value) or datatypes.ip4addr(value) then
		return value
	end
	return ""
end

local function get_clash_client_rule_csv_path(sid)
	sid = trim(sid)
	if sid == "" then
		return nil
	end
	return string.format("%s/%s.csv", CLASH_RULES_DIR, sid)
end

local function csv_escape(value)
	value = tostring(value or "")
	if value:find('[",\n\r]') then
		return '"' .. value:gsub('"', '""') .. '"'
	end
	return value
end

local function parse_csv_line(line)
	local cols = {}
	local cur = ""
	local in_quote = false
	local i = 1

	while i <= #line do
		local ch = line:sub(i, i)
		if ch == '"' then
			if in_quote and line:sub(i + 1, i + 1) == '"' then
				cur = cur .. '"'
				i = i + 1
			else
				in_quote = not in_quote
			end
		elseif ch == "," and not in_quote then
			cols[#cols + 1] = cur
			cur = ""
		else
			cur = cur .. ch
		end
		i = i + 1
	end

	cols[#cols + 1] = cur
	return cols
end

local function read_clash_client_rules_csv(sid)
	local rules = {}
	local csv_path = get_clash_client_rule_csv_path(sid)
	if not csv_path or not nixio.fs.access(csv_path) then
		return rules
	end

	local raw = nixio.fs.readfile(csv_path)
	if not raw or raw == "" then
		return rules
	end

	local first = true
	for line in tostring(raw):gsub("\r", ""):gmatch("[^\n]+") do
		local text = trim(line)
		if text ~= "" then
			if first and text:lower() == "enabled,client,policy,remarks,client_mac" then
				first = false
			else
				local cols = parse_csv_line(line)
				if #cols >= 4 then
					rules[#rules + 1] = {
						id = tostring(#rules + 1),
						enabled = cols[1] == "1" or tostring(cols[1] or ""):lower() == "true",
						ip_addr = trim(cols[2] or ""),
						policy_group = trim(cols[3] or ""),
						remarks = trim(cols[4] or ""),
						client_mac = sanitize_mac(cols[5] or "")
					}
				end
			end
		end
	end

	return rules
end

local function write_clash_client_rules_csv(sid, rows)
	local csv_path = get_clash_client_rule_csv_path(sid)
	if not csv_path then
		return false
	end

	nixio.fs.mkdirr(CLASH_RULES_DIR)
	local lines = { "enabled,client,policy,remarks,client_mac" }
	for _, row in ipairs(rows or {}) do
		lines[#lines + 1] = table.concat({
			row.enabled == "1" and "1" or "0",
			csv_escape(row.ip_addr or ""),
			csv_escape(row.policy_group or ""),
			csv_escape(row.remarks or ""),
			csv_escape(row.client_mac or "")
		}, ",")
	end

	return nixio.fs.writefile(csv_path, table.concat(lines, "\n") .. "\n")
end

local function collect_lan_clients()
	local clients = {}
	local seen = {}

	luci.sys.net.host_hints(function(mac, ipv4, _, name)
		local ip = trim(ipv4)
		local norm_mac = sanitize_mac(mac)
		if ip ~= "" and not seen[ip] then
			seen[ip] = true
			clients[#clients + 1] = {
				ip = ip,
				mac = norm_mac,
				name = trim(name) ~= "" and trim(name) or ip
			}
		end
	end)

	table.sort(clients, function(a, b)
		return tostring(a.name or a.ip) < tostring(b.name or b.ip)
	end)

	return clients
end

local function read_clash_client_rules(sid)
	return read_clash_client_rules_csv(sid)
end

local function normalize_ping_ms(value, scale)
	local num = tonumber(value)
	if not num or num <= 0 then
		return nil
	end
	local scaled = scale and (num * scale) or num
	if scaled > 0 and scaled < 1 then
		return 1
	end
	return math.floor(scaled + 0.5)
end

local function detect_tls_handshake_ms(domain, port, path, resolve_host, server_ip, is_websocket)
	if not domain or domain == "" or not port or port <= 0 then
		return nil
	end

	local final_host = (resolve_host and resolve_host ~= "") and resolve_host or domain
	local resolve_arg = ""
	if server_ip and server_ip ~= "" and final_host ~= server_ip then
		resolve_arg = string.format("--resolve '%s:%d:%s' ", final_host, port, server_ip)
	end

	local ws_headers = ""
	if is_websocket then
		ws_headers = string.format(
			"-H %s -H %s -H %s -H %s ",
			luci.util.shellquote("Connection: Upgrade"),
			luci.util.shellquote("Upgrade: websocket"),
			luci.util.shellquote("Sec-WebSocket-Key: SGVsbG8sIHdvcmxkIQ=="),
			luci.util.shellquote("Sec-WebSocket-Version: 13")
		)
	end

	local host_header = (final_host and final_host ~= "") and ("-H " .. luci.util.shellquote("Host: " .. final_host) .. " ") or ""
	local url = string.format("https://%s:%d%s", final_host, port, path or "")
	local cmd = string.format(
		"curl --http1.1 -m 3 -ksS -o /dev/null %s%s%s -w 'time_connect=%%{time_connect}\\ntime_appconnect=%%{time_appconnect}\\nhttp_code=%%{http_code}' '%s' 2>/dev/null",
		resolve_arg, host_header, ws_headers, url
	)
	local result = luci.sys.exec(cmd) or ""
	local appconnect = tonumber(result:match("time_appconnect=([0-9.]+)"))
	if appconnect and appconnect > 0 then
		return normalize_ping_ms(appconnect, 1000)
	end
	local connect = tonumber(result:match("time_connect=([0-9.]+)"))
	if connect and connect > 0 then
		return normalize_ping_ms(connect, 1000)
	end
	return nil
end

local function urlencode(str)
	if not str then return "" end
	return tostring(str):gsub("[^%w%-_%.~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end)
end

local function is_ipv6_address(addr)
	addr = tostring(addr or "")
	return addr ~= "" and addr:find(":", 1, true) ~= nil
end

local function is_local_target(addr)
	addr = tostring(addr or ""):lower()
	if addr == "" then
		return false
	end

	if addr == "localhost" or addr == "::1" or addr:match("%.local$") then
		return true
	end

	if is_ipv6_address(addr) then
		return addr:match("^fe[89ab]") ~= nil or addr:match("^fc") ~= nil or addr:match("^fd") ~= nil
	end

	local o1, o2 = addr:match("^(%d+)%.(%d+)%.")
	o1 = tonumber(o1)
	o2 = tonumber(o2)
	if not o1 or not o2 then
		return false
	end

	return o1 == 10
		or o1 == 127
		or (o1 == 169 and o2 == 254)
		or (o1 == 172 and o2 >= 16 and o2 <= 31)
		or (o1 == 192 and o2 == 168)
end

local function detect_tcp_connect_ms(domain, port)
	if not domain or domain == "" or not port or port <= 0 then
		return nil
	end

	local ip_version_arg = is_ipv6_address(domain) and "-6 " or ""
	local cmd = string.format(
		"nping %s--tcp-connect -q -c 1 -p %d %s 2>/dev/null",
		ip_version_arg,
		port,
		luci.util.shellquote(domain)
	)
	local result = luci.sys.exec(cmd) or ""
	local success = tonumber(result:match("Successful connections:%s*([0-9]+)"))
	if success and success > 0 then
		local avg_rtt = tonumber(result:match("Avg rtt:%s*([0-9.]+)ms"))
		if avg_rtt and avg_rtt > 0 and avg_rtt < 1 and not is_local_target(domain) then
			return nil
		end
		return normalize_ping_ms(avg_rtt)
	end

	return nil
end

local function get_clash_secret(sid)
	return sid .. "_ssrplus_clash"
end

local function get_clash_cache_file(sid)
	return "/etc/ssrplus/clash/" .. sid .. ".yaml"
end

local function get_clash_state_file(sid)
	return "/etc/ssrplus/clash/" .. sid .. ".cache.db"
end

local function clash_process_running()
	return luci.sys.call("(busybox ps -w 2>/dev/null || busybox ps) | grep ssr-retcp | grep -v grep >/dev/null") == 0
end

local function global_client_running()
	local process_list = luci.sys.exec("busybox ps -w 2>/dev/null || busybox ps")
	local global_server = uci:get_first("shadowsocksr", "global", "global_server", "nil")
	local global_type = global_server ~= "nil" and (uci:get("shadowsocksr", global_server, "type") or "") or ""

	if process_list:find("tcp.only.ssr.retcp")
		or process_list:find("tcp.udp.ssr.retcp")
		or process_list:find("local.ssr.retcp")
		or process_list:find("local.udp.ssr.retcp") then
		return true
	end

	if (global_type == "clash" or global_type == "v2ray" or global_type == "tuic" or global_type == "ss" or global_type == "ss-rust")
		and process_list:find("ssr%-retcp") then
		return true
	end

	if (global_type == "clash" or global_type == "v2ray" or global_type == "tuic" or global_type == "ss" or global_type == "ss-rust")
		and process_list:find("mihomo")
		and (process_list:find("/clash%-") or process_list:find("/v2ray%-") or process_list:find("/tuic%-") or process_list:find("/ss%-")) then
		return true
	end

	if global_type == "socks5"
		and process_list:find("ipt2socks")
		and (process_list:find("%-T") or process_list:find("%-%-tcp%-only")) then
		return true
	end

	return false
end

local function get_active_node_runtime(sid)
	if not sid or sid == "" or sid == "nil" or uci:get("shadowsocksr", sid) ~= "servers" then
		return nil, nil
	end

	local stype = (uci:get("shadowsocksr", sid, "type") or ""):lower()
	local proto = (uci:get("shadowsocksr", sid, "v2ray_protocol") or ""):lower()
	local backend
	local protocol

	local is_mihomo_running = luci.sys.call("pgrep -x ssr-retcp >/dev/null 2>&1") == 0

	if stype == "ss" then
		backend = translate("Mihomo")
		protocol = translate("ShadowSocks")
	elseif stype == "clash" then
		backend = translate("Mihomo")
		protocol = translate("Clash")
	elseif stype == "tuic" then
		backend = translate("Mihomo")
		protocol = translate("TUIC")
	elseif stype == "ssr" then
		backend = translate("ShadowsocksR")
	elseif stype == "ss-rust" then
		if is_mihomo_running then
			backend = translate("Mihomo")
			protocol = translate("ShadowSocks-Rust")
		else
			backend = translate("ShadowSocks-Rust")
		end
	elseif stype == "v2ray" then
		local proto_map = {
			vmess = "VMess",
			vless = "VLESS",
			trojan = "Trojan",
			socks = "SOCKS5",
			hysteria2 = "Hysteria2",
			anytls = "AnyTLS",
			shadowsocks = "Shadowsocks",
			http = "HTTP"
		}
		if is_mihomo_running then
			backend = translate("Mihomo")
		else
			backend = translate("Xray")
		end
		if proto_map[proto] then
			protocol = translate(proto_map[proto])
		end
	elseif stype == "trojan" then
		backend = translate("Trojan")
	elseif stype == "naiveproxy" then
		backend = translate("NaiveProxy")
	elseif stype == "socks5" then
		backend = translate("SOCKS5")
	elseif stype == "shadowtls" then
		backend = translate("ShadowTLS")
	elseif stype == "hysteria2" then
		backend = translate("Hysteria2")
	end

	if not backend or backend == "" then
		backend = trim(stype)
	end

	return backend, protocol
end

local function get_running_status_text()
	local sid = uci:get_first("shadowsocksr", "global", "global_server", "nil")
	local backend, protocol = get_active_node_runtime(sid)

	if backend and backend ~= "" and protocol and protocol ~= "" and backend ~= protocol then
		return string.format(translate("RUNNING in %s (%s) Mode"), backend, protocol)
	end

	if backend and backend ~= "" then
		return string.format(translate("RUNNING in %s Mode"), backend)
	end

	return translate("RUNNING")
end

local function is_active_clash_node(sid)
	if not sid then return false end
	if uci:get("shadowsocksr", sid) ~= "servers" then return false end
	if uci:get("shadowsocksr", sid, "type") ~= "clash" then return false end
	if uci:get_first("shadowsocksr", "global", "global_server") ~= sid then return false end
	return clash_process_running()
end

local function resolve_active_clash_sid(sid)
	if is_active_clash_node(sid) then
		return sid
	end

	local current_sid = uci:get_first("shadowsocksr", "global", "global_server")
	if is_active_clash_node(current_sid) then
		return current_sid
	end

	return nil
end

-- 说明：timeout 只给"主动测速"这类慢请求用；给了就不重试（避免超时翻倍）
local function clash_api_request(sid, method, path, body, timeout)
	sid = resolve_active_clash_sid(sid)
	if not sid then
		return nil
	end
	local secret = get_clash_secret(sid)
	local max_time = tonumber(timeout)
	local retry = ""
	if not max_time then
		max_time = 5
		retry = "--retry 1 "
	end
	local cmd = string.format(
		"curl -sL -m %d %s-w '\n__CURL_STATUS__:%%{http_code}' -H %s -H %s -X %s http://127.0.0.1:%s%s %s",
		max_time,
		retry,
		luci.util.shellquote("Content-Type: application/json"),
		luci.util.shellquote("Authorization: Bearer " .. secret),
		method,
		CLASH_API_PORT,
		path,
		body and ("-d " .. luci.util.shellquote(body)) or ""
	)
	local output = luci.sys.exec(cmd)
	if not output or output == "" then
		return nil
	end
	local body_output = output:gsub("\n__CURL_STATUS__:%d%d%d%s*$", "")
	local code = output:match("__CURL_STATUS__:(%d%d%d)")
	return {
		code = tonumber(code),
		body = body_output
	}
end

local function use_fw4_backend()
	return luci.sys.call("command -v fw4 >/dev/null") == 0
end

local function parse_clash_groups(raw)
	local info = json.parse(raw or "")
	local proxies = info and info.proxies or nil
	local groups = {}
	if type(proxies) ~= "table" then
		return groups
	end
	for name, value in pairs(proxies) do
		if type(value) == "table" and type(value.all) == "table" and #value.all > 0 then
			groups[#groups + 1] = {
				name = name,
				type = value.type or "",
				now = value.now or "",
				all = value.all
			}
		end
	end
	table.sort(groups, function(a, b) return tostring(a.name) < tostring(b.name) end)
	return groups
end

-- 会自己挑节点的组类型：它们的 now 就是"自动选择的结果"
local AUTO_SELECT_TYPES = {
	["url-test"] = true,
	["fallback"] = true,
	["load-balance"] = true,
	["relay"] = true,
	["smart"] = true
}

-- mihomo 的 /proxies 里每个代理都有 history:[{time, delay}]，取最后一条作为"最近一次测速延迟"
local function proxy_last_delay(proxy)
	if type(proxy) ~= "table" then
		return nil
	end
	local history = proxy.history
	if type(history) == "table" and #history > 0 then
		local last = history[#history]
		if type(last) == "table" then
			local delay = tonumber(last.delay)
			-- mihomo 用 0 表示超时/不可用
			if delay and delay > 0 then
				return delay
			end
		end
	end
	return nil
end

local function clash_proxy_map(active_sid)
	local raw = clash_api_request(active_sid, "GET", "/proxies")
	if not raw or not raw.body or raw.body == "" then
		return nil
	end
	local info = json.parse(raw.body)
	if type(info) ~= "table" or type(info.proxies) ~= "table" then
		return nil
	end
	return info.proxies
end

-- 顺着 now 一路往下追，找出流量最终落到哪个真实节点（DIRECT/REJECT 也算终点）
local function resolve_clash_leaf(proxies, name, depth)
	depth = depth or 0
	if not name or name == "" or depth > 8 then
		return nil
	end
	local proxy = proxies[name]
	if type(proxy) ~= "table" then
		return name
	end
	local now = proxy.now
	if type(proxy.all) == "table" and #proxy.all > 0 and type(now) == "string"
		and now ~= "" and now ~= name then
		return resolve_clash_leaf(proxies, now, depth + 1) or now
	end
	return name
end

-- 在 parse_clash_groups 的基础上补充：成员延迟、自动选择结果、最终落地节点
local function build_clash_group_view(proxies)
	local groups = {}
	if type(proxies) ~= "table" then
		return groups
	end
	for name, proxy in pairs(proxies) do
		if type(proxy) == "table" and type(proxy.all) == "table" and #proxy.all > 0 then
		local members = {}
		for _, member in ipairs(proxy.all) do
			-- 订阅里的「剩余流量 / 到期时间」这类伪节点不是出口，别显示成可选节点
			if not is_info_node(member) then
				local mp = proxies[member]
				local leaf = resolve_clash_leaf(proxies, member, 0)
				members[#members + 1] = {
					name = member,
					type = (type(mp) == "table" and mp.type) or "",
					delay = proxy_last_delay(mp),
					-- 成员本身是组时，它的"实际出口"
					leaf = leaf,
					leaf_delay = proxy_last_delay(proxies[leaf or ""]),
					is_group = type(mp) == "table" and type(mp.all) == "table" and #mp.all > 0,
					auto = AUTO_SELECT_TYPES[tostring((type(mp) == "table" and mp.type) or "")] == true
				}
			end
		end
		table.sort(members, function(a, b) return tostring(a.name) < tostring(b.name) end)

			local now = proxy.now or ""
			local leaf = resolve_clash_leaf(proxies, now ~= "" and now or name, 0)
			groups[#groups + 1] = {
				name = name,
				type = proxy.type or "",
				now = now,
				all = proxy.all,
				members = members,
				-- 自动选择/手动选择的最终结果（真实节点）
				resolved = leaf,
				resolved_delay = proxy_last_delay(proxies[leaf or ""]),
				delay = proxy_last_delay(proxy) or proxy_last_delay(proxies[leaf or ""]),
				auto = AUTO_SELECT_TYPES[tostring(proxy.type or "")] == true
			}
		end
	end
	table.sort(groups, function(a, b) return tostring(a.name) < tostring(b.name) end)
	return groups
end

-- url-test 用的测速地址：mihomo_urltest_url > url_test_url > 内置默认
local function get_urltest_url()
	local url = uci:get_first("shadowsocksr", "server_subscribe", "mihomo_urltest_url")
	if not url or url == "" then
		url = uci:get_first("shadowsocksr", "server_subscribe", "url_test_url")
	end
	if not url or url == "" then
		url = "https://www.gstatic.com/generate_204"
	end
	return url
end

local function parse_kv_output(raw)
	local data = {}
	for line in tostring(raw or ""):gmatch("[^\r\n]+") do
		local key, value = line:match("^([%w_]+)=(.*)$")
		if key then
			data[key] = value
		end
	end
	return data
end

local function with_detect_cache_lock(fn)
	for _ = 1, 40 do
		if nixio.fs.mkdir(SERVER_DETECT_LOCK) then
			local ok, ret = pcall(fn)
			nixio.fs.rmdir(SERVER_DETECT_LOCK)
			if ok then
				return ret
			end
			return nil
		end
		nixio.nanosleep(0, 50000000)
	end
	return nil
end

local function load_detect_cache()
	local raw = nixio.fs.readfile(SERVER_DETECT_CACHE)
	if not raw or raw == "" then
		return {}
	end
	local parsed = json.parse(raw)
	return type(parsed) == "table" and parsed or {}
end

local function save_detect_cache_entry(sid, data)
	if not sid or sid == "" then
		return
	end
	with_detect_cache_lock(function()
		local cache = load_detect_cache()
		cache[sid] = data
		nixio.fs.writefile(SERVER_DETECT_CACHE, json.stringify(cache))
	end)
end

local function read_component_state(component, action)
	if not SUPPORTED_COMPONENTS[component] then
		return nil, 400, "unsupported_component"
	end

	local mirror = luci.http.formvalue("mirror") or ""
	local cmd = string.format(
		"COMPONENT_MIRROR=%s /bin/sh %s %s 2>/dev/null",
		luci.util.shellquote(mirror),
		luci.util.shellquote(COMPONENT_HELPER),
		luci.util.shellquote(component .. "_" .. action)
	)
	return parse_kv_output(luci.sys.exec(cmd))
end

local function read_geo_state(component, action)
	local is_supported = false
	for _, item in ipairs(SUPPORTED_GEO_COMPONENTS) do
		if item.name == component then
			is_supported = true
			break
		end
	end

	if not is_supported then
		return nil, 400, "unsupported_component"
	end

	local mirror = luci.http.formvalue("mirror") or ""
	local cmd = string.format(
		"COMPONENT_MIRROR=%s /bin/sh %s %s 2>/dev/null",
		luci.util.shellquote(mirror),
		luci.util.shellquote(COMPONENT_HELPER),
		luci.util.shellquote(component .. "_" .. action)
	)
	return parse_kv_output(luci.sys.exec(cmd))
end

local function write_component_json(data)
	luci.http.prepare_content("application/json")
	luci.http.write_json({
		component = data.component or "xray",
		installed = data.installed == "1",
		current_version = data.current_version or "",
		latest_version = data.latest_version or "",
		previous_version = data.previous_version or "",
		arch = data.arch or "",
		asset = data.asset or "",
		package_manager = data.package_manager or "",
		can_upgrade = data.can_upgrade == "1",
		success = data.success == "1",
		error = data.error or "",
		message = data.message or ""
	})
end

local function write_geo_json(data)
	luci.http.prepare_content("application/json")
	luci.http.write_json({
		component = data.component or "country_mmdb",
		installed = data.installed == "1",
		current_version = data.current_version or "",
		current_version_extra = data.current_version_extra or "",
		latest_version = data.latest_version or "",
		can_upgrade = data.can_upgrade == "1",
		success = data.success == "1",
		error = data.error or "",
		message = data.message or ""
	})
end

local function shell_quote(value)
	return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'"
end

function index()
	if not nixio.fs.access("/etc/config/shadowsocksr") then
		call("act_reset")
	end
	local page
	page = entry({"admin", "services", "shadowsocksr"}, alias("admin", "services", "shadowsocksr", "client"), _("ShadowSocksR Plus+"), 10)
	page.dependent = true
	page.acl_depends = { "luci-app-ssr-plus" }
	entry({"admin", "services", "shadowsocksr", "client"}, cbi("shadowsocksr/client"), _("SSR Client"), 10).leaf = true
	entry({"admin", "services", "shadowsocksr", "servers"}, arcombine(cbi("shadowsocksr/servers"), cbi("shadowsocksr/client-config")), _("Servers Nodes"), 20).leaf = true
	entry({"admin", "services", "shadowsocksr", "control"}, cbi("shadowsocksr/control"), _("Access Control"), 30).leaf = true
	entry({"admin", "services", "shadowsocksr", "advanced"}, cbi("shadowsocksr/advanced"), _("Advanced Settings"), 50).leaf = true
	entry({"admin", "services", "shadowsocksr", "server"}, arcombine(cbi("shadowsocksr/server"), cbi("shadowsocksr/server-config")), _("SSR Server"), 60).leaf = true
	entry({"admin", "services", "shadowsocksr", "component"}, form("shadowsocksr/component"), _("Component Update"), 65).leaf = true
	entry({"admin", "services", "shadowsocksr", "status"}, form("shadowsocksr/status"), _("Status"), 70).leaf = true
	entry({"admin", "services", "shadowsocksr", "check"}, call("check_status"))
	entry({"admin", "services", "shadowsocksr", "refresh"}, call("refresh_data"))
	entry({"admin", "services", "shadowsocksr", "subscribe"}, call("subscribe"))
	entry({"admin", "services", "shadowsocksr", "component_local_status"}, call("component_local_status")).leaf = true
	entry({"admin", "services", "shadowsocksr", "component_set_mirror"}, call("component_set_mirror")).leaf = true
	entry({"admin", "services", "shadowsocksr", "component_status"}, call("component_status")).leaf = true
	entry({"admin", "services", "shadowsocksr", "component_upgrade"}, call("component_upgrade")).leaf = true
	entry({"admin", "services", "shadowsocksr", "geo_component"}, call("geo_component")).leaf = true
	entry({"admin", "services", "shadowsocksr", "geo_local_status"}, call("geo_local_status")).leaf = true
	entry({"admin", "services", "shadowsocksr", "geo_status"}, call("geo_status")).leaf = true
	entry({"admin", "services", "shadowsocksr", "geo_upgrade"}, call("geo_upgrade")).leaf = true
	entry({"admin", "services", "shadowsocksr", "checkport"}, call("check_port"))
	entry({"admin", "services", "shadowsocksr", "log"}, form("shadowsocksr/log"), _("Log"), 80).leaf = true
	entry({"admin", "services", "shadowsocksr", "get_log"}, call("get_log")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clear_log"}, call("clear_log")).leaf = true
	entry({"admin", "services", "shadowsocksr", "run"}, call("act_status"))
	entry({"admin", "services", "shadowsocksr", "ping"}, call("act_ping"))
	entry({"admin", "services", "shadowsocksr", "save_order"}, call("save_order")).leaf = true
	entry({"admin", "services", "shadowsocksr", "delete_node"}, call("act_delete_node")).leaf = true
	entry({"admin", "services", "shadowsocksr", "add_subscribe_item"}, call("add_subscribe_item")).leaf = true
	entry({"admin", "services", "shadowsocksr", "delete_subscribe_item"}, call("delete_subscribe_item")).leaf = true
	entry({"admin", "services", "shadowsocksr", "toggle_subscribe_item_enabled"}, call("toggle_subscribe_item_enabled")).leaf = true
	entry({"admin", "services", "shadowsocksr", "reset"}, call("act_reset"))
	entry({"admin", "services", "shadowsocksr", "restart"}, call("act_restart"))
	entry({"admin", "services", "shadowsocksr", "delete"}, call("act_delete"))
	entry({"admin", "services", "shadowsocksr", "clash_panel"}, call("clash_panel")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_groups"}, call("clash_groups")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_delay_test"}, call("clash_delay_test")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_switch"}, call("clash_switch")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_refresh"}, call("clash_refresh")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_reset_defaults"}, call("clash_reset_defaults")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_custom_groups"}, call("clash_custom_groups")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_custom_group_save"}, call("clash_custom_group_save")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_custom_rules"}, call("clash_custom_rules")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_custom_rules_save"}, call("clash_custom_rules_save")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_split_rules_save"}, call("clash_split_rules_save")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_client_policies"}, call("clash_client_policies")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_client_rule_save"}, call("clash_client_rule_save")).leaf = true
	entry({"admin", "services", "shadowsocksr", "clash_client_rule_clear"}, call("clash_client_rule_clear")).leaf = true
	entry({"admin", "services", "shadowsocksr", "fetch_certsha256"}, call("fetch_certsha256")).leaf = true
	entry({"admin", "services", "shadowsocksr", "fetch_certbyname"}, call("fetch_certbyname")).leaf = true
	--[[Backup]]
	entry({"admin", "services", "shadowsocksr", "backup"}, call("create_backup")).leaf = true
end

function subscribe()
	nixio.fs.remove(SERVER_DETECT_CACHE)
	local sid = luci.http.formvalue("sid") or ""
	local subscribe_arg = sid ~= "" and (" " .. luci.util.shellquote(sid)) or ""
	local ret = luci.sys.call(": > /var/log/ssrplus.log && /usr/bin/lua /usr/share/shadowsocksr/subscribe.lua" .. subscribe_arg .. " >>/var/log/ssrplus.log 2>&1")
	luci.http.prepare_content("application/json")
	luci.http.write_json({ret = ret})
end

function save_order()
	local order = luci.http.formvalue("order") or ""
	local page = parse_nonnegative_int(luci.http.formvalue("page")) or 1
	local page_size = parse_nonnegative_int(luci.http.formvalue("page_size")) or 0
	local sids = {}
	local all_sections = {}
	local server_sections = {}
	local server_positions = {}
	local section_index = {}
	local page_start
	local page_end

	for sid in order:gmatch("%S+") do
		if uci:get("shadowsocksr", sid) == "servers" and not section_index[sid] then
			sids[#sids + 1] = sid
			section_index[sid] = true
		end
	end

	uci:foreach("shadowsocksr", nil, function(section)
		all_sections[#all_sections + 1] = section[".name"]
		if section[".type"] == "servers" then
			server_sections[#server_sections + 1] = section[".name"]
			server_positions[#server_positions + 1] = #all_sections
		end
	end)

	page_start = 1
	page_end = #server_sections
	if page_size > 0 then
		page_start = ((math.max(page, 1) - 1) * page_size) + 1
		page_end = math.min(page_start + page_size - 1, #server_sections)
	end

	local page_sections = {}
	local page_lookup = {}
	for index = page_start, page_end do
		local sid = server_sections[index]
		if sid then
			page_sections[#page_sections + 1] = sid
			page_lookup[sid] = true
		end
	end

	local valid = #sids > 0 and #sids == #page_sections
	if valid then
		for _, sid in ipairs(sids) do
			if not page_lookup[sid] then
				valid = false
				break
			end
		end
	end

	if valid then
		for offset, sid in ipairs(sids) do
			local absolute_index = page_start + offset - 1
			local position = server_positions[absolute_index]
			if not position then
				valid = false
				break
			end

			local cmd = string.format(
				"uci -q reorder %s=%d >/dev/null 2>&1",
				shell_quote("shadowsocksr." .. sid),
				position - 1
			)

			if luci.sys.call(cmd) ~= 0 then
				valid = false
				break
			end
			all_sections[position] = sid
		end
		if valid then
			valid = luci.sys.call("uci -q commit shadowsocksr >/dev/null 2>&1") == 0
		end
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		ret = valid and 1 or 0,
		count = #sids,
		page = page,
		page_size = page_size
	})
end

function act_delete_node()
	local sid = luci.http.formvalue("sid")

	if not sid or sid == "" then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "missing sid" })
		return
	end

	local del_cmd = luci.sys.call("uci -q delete shadowsocksr." .. sid)
	if del_cmd ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "delete failed" })
		return
	end

	local ret_cmd = luci.sys.call("uci -q commit shadowsocksr >/dev/null 2>&1")
	if ret_cmd ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "commit failed" })
		return
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({ ret = 1, sid = sid })
end

function add_subscribe_item()
	local sid = luci.sys.exec("uci add shadowsocksr server_subscribe_item"):gsub("%s+", "")

	if not sid or sid == "" then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "add failed" })
		return
	end

	local alias = string.format("Subscribe %s", sid:sub(-4))

	-- set enabled
	local subscribe_enabled = luci.sys.call("uci -q set shadowsocksr." .. sid .. ".enabled=1")
	if subscribe_enabled ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "set enabled failed" })
		return
	end

	-- set alias
	local subscribe_alias = luci.sys.call("uci -q set shadowsocksr." .. sid .. ".alias='" .. alias .. "'")
	if subscribe_alias ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "set alias failed" })
		return
	end

	local commit_subscribe = luci.sys.call("uci -q commit shadowsocksr >/dev/null 2>&1")
	if commit_subscribe ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "commit failed" })
		return
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({ ret = 1, sid = sid, alias = alias, enabled = "1" })
end

function delete_subscribe_item()
	local sid = trim(luci.http.formvalue("sid"))
	if sid == "" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "missing sid" })
		return
	end

	local delete_subscribe_set = luci.sys.call("uci -q delete shadowsocksr." .. sid .. " 2>/dev/null")
	if delete_subscribe_set ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "delete failed" })
		return
	end

	-- commit
	local delete_subscribe_cmd = luci.sys.call("uci -q commit shadowsocksr >/dev/null 2>&1")
	if delete_subscribe_cmd ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "commit failed" })
		return
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({ ret = 1, sid = sid })
end

function toggle_subscribe_item_enabled()
	local sid = trim(luci.http.formvalue("sid"))
	local field = luci.http.formvalue("field")
	local value = luci.http.formvalue("value")

	-- 兼容旧调用方式（只传 enabled）
	if not field then
		field = "enabled"
		value = luci.http.formvalue("enabled") == "1" and "1" or "0"
	end

	-- 参数校验
	if sid == "" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "missing sid" })
		return
	end

	-- 检查 sid 对应的 section 类型
	if uci:get("shadowsocksr", sid) ~= "server_subscribe_item" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "invalid_sid" })
		return
	end

	-- 白名单：只允许以下字段
	local allowed_fields = { enabled = true, alias = true, url = true }
	if not allowed_fields[field] then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "unsupported field" })
		return
	end

	-- 处理字段值
	if field == "enabled" then
		value = (value == "1" or value == "true") and "1" or "0"
	elseif field == "alias" or field == "url" then
		value = value and trim(value) or ""
	end

	-- 转义 value 中的单引号（避免破坏 uci 命令）
	local escaped_value = value:gsub("'", "'\\''")

	-- 使用外部 uci 命令设置值
	local set_cmd = string.format("uci -q set shadowsocksr.%s.%s='%s'", sid, field, escaped_value)
	local set_ret = luci.sys.call(set_cmd .. " >/dev/null 2>&1")
	if set_ret ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "uci set failed" })
		return
	end

	-- 提交更改
	local ret_cmd = luci.sys.call("uci -q commit shadowsocksr >/dev/null 2>&1")
	if ret_cmd ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ ret = 0, error = "commit failed" })
		return
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({ ret = 1, sid = sid, field = field, value = value })
end

function component_status()
	local component = luci.http.formvalue("component")
	local data, status, err = read_component_state(component, "info")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_component_json({component = component, error = err or "bad_request"})
		return
	end
	write_component_json(data)
end

function component_local_status()
	local component = luci.http.formvalue("component")
	local data, status, err = read_component_state(component, "local_info")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_component_json({component = component, error = err or "bad_request"})
		return
	end
	write_component_json(data)
end

function component_set_mirror()
	local mirror = luci.http.formvalue("mirror") or "direct"
	local allowed = {
		direct = true,
		ghproxy = true,
		ghproxy_cc = true,
		ghfast = true,
		jsdelivr = true
	}

	if not allowed[mirror] then
		mirror = "direct"
	end

	uci:set("shadowsocksr", "@global[0]", "component_mirror", mirror)
	uci:commit("shadowsocksr")

	luci.http.prepare_content("application/json")
	luci.http.write_json({ ret = 1, mirror = mirror })
end

function component_upgrade()
	local component = luci.http.formvalue("component")
	local data, status, err = read_component_state(component, "upgrade")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_component_json({component = component, error = err or "bad_request", success = "0"})
		return
	end

	local info = read_component_state(component, "info")
	if info then
		for key, value in pairs(info) do
			if data[key] == nil or data[key] == "" then
				data[key] = value
			end
		end
		if data.success == "1" then
			data.can_upgrade = info.can_upgrade
		end
	end

	write_component_json(data)
end

function geo_status()
	local component = luci.http.formvalue("component")
	local data, status, err = read_geo_state(component, "info")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_geo_json({component = component, error = err or "bad_request"})
		return
	end
	write_geo_json(data)
end

function geo_component()
	local component = {}
	for _, item in ipairs(SUPPORTED_GEO_COMPONENTS) do
		local available = true
		if item.require then
			available = nixio.fs.access(item.require)
		end
		if available then
			table.insert(component, item.name)
		end
	end
	write_geo_json({ component = component })
end

function geo_local_status()
	local component = luci.http.formvalue("component")
	local data, status, err = read_geo_state(component, "local_info")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_geo_json({component = component, error = err or "bad_request"})
		return
	end
	write_geo_json(data)
end

function geo_upgrade()
	local component = luci.http.formvalue("component")
	local data, status, err = read_geo_state(component, "upgrade")
	if not data then
		luci.http.status(status or 500, "Bad Request")
		write_geo_json({component = component, error = err or "bad_request", success = "0"})
		return
	end

	local info = read_geo_state(component, "info")
	if info then
		for key, value in pairs(info) do
			if data[key] == nil or data[key] == "" then
				data[key] = value
			end
		end
		if data.success == "1" then
			data.can_upgrade = info.can_upgrade
		end
	end
	
	write_geo_json(data)
end

function act_status()
	local e = {}
	e.running = global_client_running()
	if e.running then
		e.status_text = get_running_status_text()
	end
	luci.http.prepare_content("application/json")
	luci.http.write_json(e)
end

function clash_panel()
	local sid = luci.http.formvalue("sid")
	if uci:get("shadowsocksr", sid) ~= "servers" or uci:get("shadowsocksr", sid, "type") ~= "clash" then
		luci.http.status(404, "Not Found")
		return
	end
	luci.template.render("shadowsocksr/clash_panel", {
		sid = sid,
		alias = uci:get("shadowsocksr", sid, "alias") or sid
	})
end

function clash_groups()
	local sid = luci.http.formvalue("sid")
	local groups = {}
	local delays = {}
	local active_sid = resolve_active_clash_sid(sid)
	local active = active_sid ~= nil
	if active then
		local proxies = clash_proxy_map(active_sid)
		if proxies then
			groups = build_clash_group_view(proxies)
			for name, proxy in pairs(proxies) do
				local delay = proxy_last_delay(proxy)
				if delay then
					delays[name] = delay
				end
			end
		end
	end
	luci.http.prepare_content("application/json")
	luci.http.write_json({
		active = active,
		sid = active_sid,
		groups = groups,
		-- 所有代理（含组自身）的最近一次测速延迟，name -> ms
		delays = delays,
		test_url = get_urltest_url(),
		urltest_enabled = uci:get_first("shadowsocksr", "server_subscribe", "mihomo_urltest") or "0",
		test_interval = uci:get_first("shadowsocksr", "server_subscribe", "mihomo_urltest_interval") or "300"
	})
end

-- 对某个代理组做一次整组测速（GET /group/<name>/delay），返回每个成员的延迟
function clash_delay_test()
	local sid = luci.http.formvalue("sid")
	local group = luci.http.formvalue("group")
	if not group or group == "" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({success = false, message = "missing group"})
		return
	end

	local active_sid = resolve_active_clash_sid(sid)
	if not active_sid then
		luci.http.status(409, "Conflict")
		luci.http.prepare_content("application/json")
		luci.http.write_json({success = false, message = "inactive"})
		return
	end

	local timeout = tonumber(luci.http.formvalue("timeout")) or 5000
	if timeout < 500 then timeout = 500 end
	if timeout > 15000 then timeout = 15000 end
	local url = get_urltest_url()
	local path = string.format("/group/%s/delay?url=%s&timeout=%d",
		urlencode(group), urlencode(url), timeout)

	-- 整组测速是并发的，但最坏情况仍可能等满 timeout，curl 多留 10s 余量
	local ret = clash_api_request(active_sid, "GET", path, nil, math.ceil(timeout / 1000) + 10)
	local ok = ret ~= nil and ret.code ~= nil and ret.code >= 200 and ret.code < 300
	local delays = {}
	if ok then
		local parsed = json.parse(ret.body or "")
		if type(parsed) == "table" then
			for name, delay in pairs(parsed) do
				local value = tonumber(delay)
				-- mihomo 用 0 表示超时/不可用，转成 false 让前端显示"超时"
				delays[name] = (value and value > 0) and value or false
			end
		end
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = ok,
		group = group,
		delays = delays,
		url = url,
		timeout = timeout,
		code = ret and ret.code or nil
	})
end

function clash_switch()
	local sid = luci.http.formvalue("sid")
	local group = luci.http.formvalue("group")
	local name = luci.http.formvalue("name")
	if not sid or not group or not name then
		luci.http.status(400, "Bad Request")
		return
	end
	local active_sid = resolve_active_clash_sid(sid)
	if not active_sid then
		luci.http.status(409, "Conflict")
		luci.http.prepare_content("application/json")
		luci.http.write_json({success = false, message = "inactive"})
		return
	end
	local body = string.format('{"name":"%s"}', tostring(name):gsub('"', '\\"'))
	local path = "/proxies/" .. urlencode(group)
	local ret = clash_api_request(active_sid, "PUT", path, body)
	luci.http.prepare_content("application/json")
	luci.http.write_json({success = ret ~= nil and ret.code and ret.code >= 200 and ret.code < 300, sid = active_sid})
end

function clash_refresh()
	local sid = luci.http.formvalue("sid")
	if not sid or uci:get("shadowsocksr", sid) ~= "servers" or uci:get("shadowsocksr", sid, "type") ~= "clash" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({success = false})
		return
	end
	local cmd = string.format("/etc/init.d/shadowsocksr clash_cache %s >/dev/null 2>&1", luci.util.shellquote(sid))
	local ok = luci.sys.call(cmd) == 0
	local reapplied = false
	if ok and is_active_clash_node(sid) then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		reapplied = true
	end
	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = ok,
		cached = nixio.fs.access(get_clash_cache_file(sid)),
		reapplied = reapplied
	})
end

function clash_reset_defaults()
	local sid = luci.http.formvalue("sid")
	if not sid or uci:get("shadowsocksr", sid) ~= "servers" or uci:get("shadowsocksr", sid, "type") ~= "clash" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({success = false})
		return
	end

	local state_file = get_clash_state_file(sid)
	local cleared = false
	if nixio.fs.access(state_file) then
		cleared = nixio.fs.remove(state_file) or false
	else
		cleared = true
	end

	local reapplied = false
	if cleared and is_active_clash_node(sid) then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		reapplied = true
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = cleared,
		reapplied = reapplied
	})
end

-- ---------------------------------------------------------------------------
-- 自定义节点组
--
-- 定义存在 /etc/ssrplus/custom_groups.conf，一行一组：
--   <组名> \t <select|url-test> \t <关键字1,关键字2,...>
-- 节点匹配用「关键字包含」而不是全等：订阅一更新节点编号就变，写死全等下次就空了。
-- ---------------------------------------------------------------------------

local function read_custom_group_defs()
	local defs = {}
	local data = nixio.fs.readfile(CUSTOM_GROUPS_FILE)
	if not data or data == "" then
		return defs
	end
	for line in tostring(data):gmatch("[^\r\n]+") do
		local name, gtype, keywords = line:match("^([^\t]+)\t?([^\t]*)\t?([^\t]*)")
		if name and name ~= "" then
			local words = {}
			for word in tostring(keywords or ""):gmatch("[^,]+") do
				words[#words + 1] = word
			end
			defs[#defs + 1] = {
				name = name,
				type = (gtype == "url-test" or gtype == "fallback") and gtype or "select",
				keywords = words
			}
		end
	end
	return defs
end

local function write_custom_group_defs(defs)
	local lines = {}
	for _, def in ipairs(defs) do
		lines[#lines + 1] = table.concat({
			def.name, def.type, table.concat(def.keywords or {}, ",")
		}, "\t")
	end
	nixio.fs.writefile(CUSTOM_GROUPS_FILE, #lines > 0 and (table.concat(lines, "\n") .. "\n") or "")
end

-- 列出可选的真实节点 + 已定义的自定义组（附带实际命中的节点）
function clash_custom_groups()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	local nodes = {}
	local defs = read_custom_group_defs()

	if active_sid then
		local proxies = clash_proxy_map(active_sid)
		if proxies then
			for name, proxy in pairs(proxies) do
				if type(proxy) == "table"
					and not (type(proxy.all) == "table" and #proxy.all > 0)
					and not NON_NODE_NAMES[name]
					and not is_info_node(name) then
					nodes[#nodes + 1] = name
				end
			end
			table.sort(nodes)
		end
	end

	for _, def in ipairs(defs) do
		local matched = {}
		for _, node in ipairs(nodes) do
			local lower = node:lower()
			for _, key in ipairs(def.keywords) do
				if lower:find(tostring(key):lower(), 1, true) then
					matched[#matched + 1] = node
					break
				end
			end
		end
		def.matched = matched
		def.count = #matched
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		active = active_sid ~= nil,
		sid = active_sid,
		nodes = nodes,
		defs = defs
	})
end

function clash_custom_group_save()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	if not active_sid then
		luci.http.status(409, "Conflict")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "inactive" })
		return
	end

	local name = luci.util.trim(tostring(luci.http.formvalue("name") or ""))
	local remove = luci.http.formvalue("remove") == "1"
	if name == "" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "missing name" })
		return
	end

	local defs = read_custom_group_defs()
	if remove then
		local kept = {}
		for _, def in ipairs(defs) do
			if def.name ~= name then
				kept[#kept + 1] = def
			end
		end
		defs = kept
	else
		local keywords = {}
		for word in tostring(luci.http.formvalue("keywords") or ""):gmatch("[^,]+") do
			keywords[#keywords + 1] = luci.util.trim(word)
		end
		if #keywords == 0 then
			luci.http.status(400, "Bad Request")
			luci.http.prepare_content("application/json")
			luci.http.write_json({ success = false, message = "missing keywords" })
			return
		end
		local gtype = luci.http.formvalue("type") == "url-test" and "url-test" or "select"
		local replaced = false
		for _, def in ipairs(defs) do
			if def.name == name then
				def.type = gtype
				def.keywords = keywords
				replaced = true
				break
			end
		end
		if not replaced then
			defs[#defs + 1] = { name = name, type = gtype, keywords = keywords }
		end
	end
	write_custom_group_defs(defs)

	-- 重新生成运行时配置，复用 init.d 的同两步（raw/overlay 已在原位）
	local workdir = CLASH_WORKDIR_ROOT .. active_sid
	local runtime = workdir .. "/config.yaml"
	local helper = string.format("/usr/bin/lua %s", luci.util.shellquote(CLASH_YAML_HELPER))
	local regen = luci.sys.call(string.format("%s merge %s %s %s >/dev/null 2>&1",
		helper,
		luci.util.shellquote(workdir .. "/raw.yaml"),
		luci.util.shellquote(workdir .. "/overlay.yaml"),
		luci.util.shellquote(runtime)))
	if regen ~= 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "regen_failed" })
		return
	end
	luci.sys.call(string.format("%s append_client_policy_rules %s %s >/dev/null 2>&1",
		helper, luci.util.shellquote(runtime), luci.util.shellquote(active_sid)))

	-- 热重载：mihomo 原生接口，不重启进程、不重播连接
	local body = string.format('{"path":"%s"}', runtime)
	local ret = clash_api_request(active_sid, "PUT", "/configs?force=true", body, 20)
	local ok = ret ~= nil and ret.code ~= nil and ret.code >= 200 and ret.code < 300
	local restarted = false
	if not ok then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		restarted = true
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = ok,
		restarted = restarted,
		code = ret and ret.code or nil
	})
end

-- ---------------------------------------------------------------------------
-- 自定义域名规则 / 分流规则
--
-- 两类规则都会由 clash_yaml.lua 的 inject_custom_rules() 插到订阅规则最前面，
-- 按列表顺序匹配：
--   1) 分流规则（面板「分流规则」页签管理）：结构化保存在
--      /etc/ssrplus/split_rules.json，保存时编译为 /etc/ssrplus/split_rules.conf
--      （按列表顺序；已停用的规则不写入）。内置 8 个 GEOSITE 预设，也可自定义
--      GEOSITE / DOMAIN / DOMAIN-SUFFIX / DOMAIN-KEYWORD / DOMAIN-REGEX / IP-CIDR。
--   2) 手写规则：/etc/ssrplus/custom_rules.conf，一行一条 Clash 原生规则
--      （# 注释、空行忽略），排在分流规则之后、订阅规则之前。
-- 这里只负责读写文件 + 重新生成运行时配置 + 热重载。
-- ---------------------------------------------------------------------------

local SPLIT_RULES_STATE_FILE = "/etc/ssrplus/split_rules.json"
local SPLIT_RULES_CONF_FILE = "/etc/ssrplus/split_rules.conf"
local SPLIT_RULES_CONF_HEADER = "# Auto-generated by luci-app-ssr-plus split rules panel. Do not edit."
local LEGACY_SPLIT_BEGIN = "# --- neo service split ---"
local LEGACY_SPLIT_END = "end neo service split"

local SPLIT_PRESETS = {
	{ key = "youtube",    geosite = "youtube",         label = "YouTube" },
	{ key = "tiktok",     geosite = "tiktok",          label = "TikTok" },
	{ key = "telegram",   geosite = "telegram",        label = "Telegram" },
	{ key = "twitter",    geosite = "twitter",         label = "Twitter / X" },
	{ key = "google",     geosite = "google",          label = "Google" },
	{ key = "cloudflare", geosite = "cloudflare",      label = "Cloudflare" },
	{ key = "github",     geosite = "github",          label = "GitHub" },
	{ key = "ai_noncn",   geosite = "category-ai-!cn", label = "AI Services (Non-Mainland China)" }
}
local SPLIT_PRESET_BY_KEY = {}
local SPLIT_PRESET_BY_GEOSITE = {}
for _, preset in ipairs(SPLIT_PRESETS) do
	SPLIT_PRESET_BY_KEY[preset.key] = preset
	SPLIT_PRESET_BY_GEOSITE[preset.geosite] = preset
end

local SPLIT_MATCH_TYPES = {
	["GEOSITE"] = true,
	["DOMAIN"] = true,
	["DOMAIN-SUFFIX"] = true,
	["DOMAIN-KEYWORD"] = true,
	["DOMAIN-REGEX"] = true,
	["IP-CIDR"] = true,
	["IP-CIDR6"] = true
}

local function split_bool(value)
	if value == nil then
		return true
	end
	if value == false or value == 0 or value == "0" or value == "false" or value == "off" then
		return false
	end
	return true
end

local function sanitize_split_values(values, rtype)
	local list = {}
	if type(values) == "table" then
		for _, item in ipairs(values) do
			list[#list + 1] = item
		end
	elseif type(values) == "string" then
		for line in tostring(values):gmatch("[^\r\n]+") do
			list[#list + 1] = line
		end
	end

	local out = {}
	for _, item in ipairs(list) do
		local value = trim(tostring(item or ""))
		if value ~= "" and #value <= 200
			and not value:find(",", 1, true) and not value:find("[\r\n]") then
			local ok = false
			if rtype == "GEOSITE" then
				ok = value:match("^[%w_%-%!%.]+$") ~= nil
			elseif rtype == "IP-CIDR" or rtype == "IP-CIDR6" then
				ok = value:match("^[%x%.:/]+$") ~= nil and value:find("/", 1, true) ~= nil
			else
				ok = value:find("%s") == nil
			end
			if ok then
				out[#out + 1] = value
			end
			if #out >= 200 then
				break
			end
		end
	end
	return out
end

local function sanitize_split_rule(raw)
	if type(raw) ~= "table" then
		return nil
	end
	local policy = trim(tostring(raw.policy or ""))
	if policy == "" or #policy > 120 or policy:find(",", 1, true) or policy:find("[\r\n]") then
		return nil
	end
	local enabled = split_bool(raw.enabled)

	if tostring(raw.source or "") == "preset" then
		local preset = SPLIT_PRESET_BY_KEY[tostring(raw.service or "")]
		if not preset then
			return nil
		end
		return {
			name = preset.label,
			source = "preset",
			service = preset.key,
			match = "GEOSITE",
			values = { preset.geosite },
			policy = policy,
			enabled = enabled
		}
	end

	local name = trim(tostring(raw.name or ""))
	if name == "" then
		name = "Custom"
	end
	if #name > 200 then
		-- 按 UTF-8 字符边界截断，避免把中文名字从多字节字符中间切开
		local parts, size = {}, 0
		for ch in name:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
			if size + #ch > 200 then
				break
			end
			parts[#parts + 1] = ch
			size = size + #ch
		end
		name = table.concat(parts)
	end
	local rtype = trim(tostring(raw.match or "DOMAIN-SUFFIX")):upper()
	if rtype == "IP-CIDR6" then
		rtype = "IP-CIDR"
	end
	if not SPLIT_MATCH_TYPES[rtype] then
		return nil
	end
	local values = sanitize_split_values(raw.values, rtype)
	if #values == 0 then
		return nil
	end
	return {
		name = name,
		source = "custom",
		match = rtype,
		values = values,
		policy = policy,
		enabled = enabled
	}
end

local function split_rule_lines(rule)
	local lines = {}
	if not rule.enabled then
		return lines
	end
	for _, value in ipairs(rule.values or {}) do
		local rtype = rule.match
		local suffix = ""
		if rtype == "IP-CIDR" or rtype == "IP-CIDR6" then
			rtype = tostring(value):find(":", 1, true) and "IP-CIDR6" or "IP-CIDR"
			suffix = ",no-resolve"
		end
		lines[#lines + 1] = string.format("%s,%s,%s%s", rtype, value, rule.policy, suffix)
	end
	return lines
end

local function write_split_rules_state(rules)
	nixio.fs.writefile(SPLIT_RULES_STATE_FILE,
		json.stringify({ version = 1, rules = rules }) .. "\n")
end

local function write_split_rules_conf(rules)
	local lines = { SPLIT_RULES_CONF_HEADER }
	for _, rule in ipairs(rules or {}) do
		for _, line in ipairs(split_rule_lines(rule)) do
			lines[#lines + 1] = line
		end
	end
	nixio.fs.writefile(SPLIT_RULES_CONF_FILE, table.concat(lines, "\n") .. "\n")
end

local function read_split_rules_state()
	local raw = nixio.fs.readfile(SPLIT_RULES_STATE_FILE)
	if not raw or raw == "" then
		return nil
	end
	local parsed = json.parse(raw)
	if type(parsed) ~= "table" or type(parsed.rules) ~= "table" then
		return nil
	end
	local rules = {}
	for _, item in ipairs(parsed.rules) do
		local rule = sanitize_split_rule(item)
		if rule then
			rules[#rules + 1] = rule
		end
	end
	return rules
end

-- 旧版「按服务分流配置器」把 GEOSITE 规则写进 custom_rules.conf 的标记段。
-- 首次访问新面板时把标记段里的 GEOSITE 规则迁到 split_rules.json，并从手写文件里摘掉，
-- 避免面板里停用某条规则后旧副本还在生效。
local function migrate_legacy_split_rules()
	if nixio.fs.access and nixio.fs.access(SPLIT_RULES_STATE_FILE) then
		return false
	end
	local raw = nixio.fs.readfile(CUSTOM_RULES_FILE)
	if not raw or raw == "" then
		return false
	end
	local in_block = false
	local found = false
	local migrated = {}
	local kept = {}
	for line in (tostring(raw) .. "\n"):gmatch("([^\r\n]*)\n") do
		local text = trim(line)
		if text == LEGACY_SPLIT_BEGIN then
			in_block = true
			found = true
		elseif in_block then
			if text:find(LEGACY_SPLIT_END, 1, true) then
				in_block = false
			else
				local rtype, arg, policy = text:match("^([A-Z%-]+),([^,]+),(.+)$")
				local preset = rtype == "GEOSITE" and SPLIT_PRESET_BY_GEOSITE[trim(arg or "")] or nil
				policy = trim(policy or "")
				if preset and policy ~= "" then
					migrated[#migrated + 1] = {
						name = preset.label,
						source = "preset",
						service = preset.key,
						match = "GEOSITE",
						values = { preset.geosite },
						policy = policy,
						enabled = true
					}
				elseif text ~= "" then
					kept[#kept + 1] = line
				end
			end
		else
			kept[#kept + 1] = line
		end
	end
	if not found then
		return false
	end
	local manual = table.concat(kept, "\n"):gsub("\n+$", "")
	if manual ~= "" then
		manual = manual .. "\n"
	end
	nixio.fs.writefile(CUSTOM_RULES_FILE, manual)
	write_split_rules_state(migrated)
	write_split_rules_conf(migrated)
	return true
end

-- 规则的目标必须是已经存在的策略：列真实代理组名给面板做提示，
-- DIRECT/REJECT 这类内置策略单独补上。
function clash_custom_rules()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	local policies = {}

	if active_sid then
		local proxies = clash_proxy_map(active_sid)
		if proxies then
			for name, proxy in pairs(proxies) do
				if type(proxy) == "table" and type(proxy.all) == "table" and #proxy.all > 0 then
					policies[#policies + 1] = name
				end
			end
		end
	end
	for _, name in ipairs({ "DIRECT", "REJECT" }) do
		policies[#policies + 1] = name
	end
	table.sort(policies)

	migrate_legacy_split_rules()
	local split_rules = read_split_rules_state() or {}

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		active = active_sid ~= nil,
		sid = active_sid,
		policies = policies,
		rules = nixio.fs.readfile(CUSTOM_RULES_FILE) or "",
		split_rules = split_rules
	})
end

-- 写入手写 / 分流规则文件后，重生成运行时 config.yaml 并热重载 Mihomo。
-- 用 exec 而不是 call：要把 merge 打印的 custom_rules/skipped 统计带回去。
local function apply_clash_custom_rules(active_sid)
	local workdir = CLASH_WORKDIR_ROOT .. active_sid
	local runtime = workdir .. "/config.yaml"
	local helper = string.format("/usr/bin/lua %s", luci.util.shellquote(CLASH_YAML_HELPER))

	local stats = luci.sys.exec(string.format("%s merge %s %s %s 2>/dev/null",
		helper,
		luci.util.shellquote(workdir .. "/raw.yaml"),
		luci.util.shellquote(workdir .. "/overlay.yaml"),
		luci.util.shellquote(runtime)))
	if not stats or stats == "" then
		return { success = false, message = "regen_failed" }
	end

	luci.sys.call(string.format("%s append_client_policy_rules %s %s >/dev/null 2>&1",
		helper, luci.util.shellquote(runtime), luci.util.shellquote(active_sid)))

	local injected = tonumber(string.match(stats, "custom_rules=(%d+)"))
	local skipped = tonumber(string.match(stats, "custom_rules_skipped=(%d+)"))

	-- 热重载：mihomo 原生接口，不重启进程、不重播连接
	local body = string.format('{"path":"%s"}', runtime)
	local ret = clash_api_request(active_sid, "PUT", "/configs?force=true", body, 20)
	local ok = ret ~= nil and ret.code ~= nil and ret.code >= 200 and ret.code < 300
	local restarted = false
	if not ok then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		restarted = true
	end

	return {
		success = ok or restarted,
		restarted = restarted,
		injected = injected,
		skipped = skipped,
		code = ret and ret.code or nil
	}
end

function clash_custom_rules_save()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	if not active_sid then
		luci.http.status(409, "Conflict")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "inactive" })
		return
	end

	migrate_legacy_split_rules()

	-- 只做最基本的规整：去掉 CR 与首尾空白行，注释原样留着（面板上还能看懂）
	local text = tostring(luci.http.formvalue("rules") or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
	text = text:gsub("^%s*\n", ""):gsub("\n%s*$", "")
	if text:sub(-1) ~= "\n" then
		text = text .. "\n"
	end
	if text == "\n" then
		text = ""
	end
	nixio.fs.writefile(CUSTOM_RULES_FILE, text)

	luci.http.prepare_content("application/json")
	luci.http.write_json(apply_clash_custom_rules(active_sid))
end

-- 分流规则页签：保存结构化列表（顺序 / 启停 / 自定义内容），编译成
-- split_rules.conf 后与手写规则一起重新注入并热重载。
function clash_split_rules_save()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	if not active_sid then
		luci.http.status(409, "Conflict")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "inactive" })
		return
	end

	local parsed = json.parse(luci.http.formvalue("rules") or "[]")
	if type(parsed) ~= "table" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, message = "invalid rules" })
		return
	end

	migrate_legacy_split_rules()

	local rules = {}
	for _, item in ipairs(parsed) do
		local rule = sanitize_split_rule(item)
		if rule then
			rules[#rules + 1] = rule
		end
	end
	write_split_rules_state(rules)
	write_split_rules_conf(rules)

	local result = apply_clash_custom_rules(active_sid)
	result.rules = rules
	luci.http.prepare_content("application/json")
	luci.http.write_json(result)
end
function clash_client_policies()
	local sid = luci.http.formvalue("sid")
	local active_sid = resolve_active_clash_sid(sid)
	local groups = {}
	if active_sid then
		local raw = clash_api_request(active_sid, "GET", "/proxies")
		if raw then
			groups = parse_clash_groups(raw.body)
		end
	end

	local policies = {}
	local seen = {}
	for _, group in ipairs(groups or {}) do
		if group.name and not seen[group.name] then
			seen[group.name] = true
			policies[#policies + 1] = {
				name = group.name,
				label = group.name,
				type = group.type or ""
			}
		end
		for _, proxy_name in ipairs(group.all or {}) do
			if proxy_name and proxy_name ~= "" and not seen[proxy_name] then
				seen[proxy_name] = true
				policies[#policies + 1] = {
					name = proxy_name,
					label = proxy_name,
					type = "proxy"
				}
			end
		end
	end

	table.sort(policies, function(a, b)
		return tostring(a.label or a.name) < tostring(b.label or b.name)
	end)

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		active = active_sid ~= nil,
		sid = active_sid,
		clients = collect_lan_clients(),
		rules = read_clash_client_rules(sid),
		policies = policies
	})
end

function clash_client_rule_save()
	local sid = luci.http.formvalue("sid")
	local rows = {}
	local max_rows = tonumber(luci.http.formvalue("count") or "0") or 0

	for index = 1, math.min(max_rows, 256) do
		local prefix = string.format("rule_%d_", index)
		local ip_addr = normalize_client_ip(luci.http.formvalue(prefix .. "ip_addr"))
		local enabled = luci.http.formvalue(prefix .. "enabled") == "1" and "1" or "0"
		local remarks = trim(luci.http.formvalue(prefix .. "remarks"))
		local policy_group = trim(luci.http.formvalue(prefix .. "policy_group"))
		local client_mac = sanitize_mac(luci.http.formvalue(prefix .. "client_mac"))

		if ip_addr ~= "" and policy_group ~= "" then
			rows[#rows + 1] = {
				enabled = enabled,
				remarks = remarks,
				ip_addr = ip_addr,
				client_mac = client_mac,
				policy_group = policy_group
			}
		end
	end

	if not sid or sid == "" or uci:get("shadowsocksr", sid) ~= "servers" or uci:get("shadowsocksr", sid, "type") ~= "clash" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, error = "invalid_sid" })
		return
	end

	write_clash_client_rules_csv(sid, rows)

	local active_sid = resolve_active_clash_sid(sid)
	local current_sid = uci:get_first("shadowsocksr", "global", "global_server")
	local reapplied = false
	if sid and sid ~= "" and uci:get("shadowsocksr", sid) == "servers"
		and uci:get("shadowsocksr", sid, "type") == "clash"
		and current_sid == sid then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		reapplied = true
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = true,
		count = #rows,
		reapplied = reapplied,
		rules = read_clash_client_rules(sid)
	})
end

function clash_client_rule_clear()
	local sid = luci.http.formvalue("sid")

	if not sid or sid == "" or uci:get("shadowsocksr", sid) ~= "servers" or uci:get("shadowsocksr", sid, "type") ~= "clash" then
		luci.http.status(400, "Bad Request")
		luci.http.prepare_content("application/json")
		luci.http.write_json({ success = false, error = "invalid_sid" })
		return
	end

	local csv_path = get_clash_client_rule_csv_path(sid)
	if csv_path and nixio.fs.access(csv_path) then
		nixio.fs.remove(csv_path)
	end

	local current_sid = uci:get_first("shadowsocksr", "global", "global_server")
	local reapplied = false
	if sid and sid ~= "" and uci:get("shadowsocksr", sid) == "servers"
		and uci:get("shadowsocksr", sid, "type") == "clash"
		and current_sid == sid then
		luci.sys.call("/etc/init.d/shadowsocksr restart >/dev/null 2>&1 &")
		reapplied = true
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json({
		success = true,
		reapplied = reapplied,
		rules = {}
	})
end

function fetch_certsha256()
	local function fetch_cert_sha256(host, port, sni, timeout, http3)
		if not host then return "" end
		port = tonumber(port) or 443
		sni = sni or host
		timeout = tonumber(timeout) or 5
		local cmd
		if http3 then
			cmd = string.format(
				"timeout %d curl --http3 -k -w '%%{certs}' -o /dev/null https://%s:%d 2>/dev/null " ..
				"| awk 'BEGIN{c=0}/BEGIN CERT/{c++} c==1{print} /END CERT/{if(c==1)exit}' " ..
				"| openssl x509 -outform der 2>/dev/null " ..
				"| sha256sum 2>/dev/null",
				timeout, host, port
			)
		else
			cmd = string.format(
				"timeout %d openssl s_client -connect %s:%d -servername %s -showcerts </dev/null 2>/dev/null " ..
				"| awk 'BEGIN{c=0}/BEGIN CERT/{c++} c==1{print} /END CERT/{if(c==1)exit}' " ..
				"| openssl x509 -outform der 2>/dev/null " ..
				"| sha256sum 2>/dev/null",
				timeout, host, port, sni
			)
		end
		local out = trim(luci.sys.exec(cmd))
		local fp = out:match("^([0-9a-fA-F]+)")
		if not fp or fp:lower():match("^e3b0c44298fc1c149afbf4c8996fb924") then
			return ""
		end
		return fp:upper()
	end

	local sid = luci.http.formvalue("sid") or ""
	local address = (sid ~= "") and uci:get("shadowsocksr", sid, "server") or ""
	local port_raw = (sid ~= "") and uci:get("shadowsocksr", sid, "server_port") or ""
	local port = tonumber(port_raw) or 0
	local sni = (id ~= "") and uci:get("shadowsocksr", sid, "tls_host") or ""
	sni = (sni and sni ~= "") and sni or address
	local protocol = uci:get("shadowsocksr", id, "v2ray_protocol") or ""
	local h3, timeout = false, 10
	if protocol == "hysteria2" then
		h3 = true
		timeout = 60
		if port == 0 then
			local hop = uci:get("shadowsocksr", id, "port_range") or "0"
			port = tonumber(hop:match("^%s*(%d+)"))
		end
	end
	if address == "" or port == 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ code = 0, msg = "Address or Port is invalid" })
		return
	end
	local data = fetch_cert_sha256(address, port, sni, timeout, h3)
	luci.http.prepare_content("application/json")
	luci.http.write_json(data ~= "" and { code = 1, data = data } or { code = 0 })
end

function fetch_certbyname()
	local function fetch_cert_byname(host, port, sni, timeout)
		if not host then return "" end
		port = tonumber(port) or 443
		sni = sni or host
		timeout = tonumber(timeout) or 5
        
		local cmd = string.format(
			"timeout %d openssl s_client -connect %s:%d -servername %s -showcerts </dev/null 2>/dev/null " ..
			"| openssl x509 -noout -subject 2>/dev/null " ..
			"| awk '{gsub(/^.*=[[:space:]]*/, \"\"); gsub(/,.*$/, \"\"); print}'",
			timeout, host, port, sni
		)
        
		local out = trim(luci.sys.exec(cmd))
        
		if out == "" then
			return ""
		end
		return out
	end

	local sid = luci.http.formvalue("sid") or ""
	local address = (sid ~= "") and uci:get("shadowsocksr", sid, "server") or ""
	local port_raw = (sid ~= "") and uci:get("shadowsocksr", sid, "server_port") or ""
	local port = tonumber(port_raw) or 0
	local sni = (id ~= "") and uci:get("shadowsocksr", sid, "tls_host") or ""
	sni = (sni and sni ~= "") and sni or address
	if address == "" or port == 0 then
		luci.http.prepare_content("application/json")
		luci.http.write_json({ code = 0, msg = "Address or Port is invalid" })
		return
	end
	local data = fetch_cert_byname(address, port, sni, 5)
	luci.http.prepare_content("application/json")
	luci.http.write_json(data ~= "" and { code = 1, data = data } or { code = 0 })
end

function act_ping()
	local e = {}
	local domain = luci.http.formvalue("domain")
	local port = tonumber(luci.http.formvalue("port") or 0)
	local transport = (luci.http.formvalue("transport") or ""):lower()
	local wsPath = luci.http.formvalue("wsPath") or ""
	local host = luci.http.formvalue("host") or ""
	local tls_host = luci.http.formvalue("tlsHost") or ""
	local tls = luci.http.formvalue("tls")
	local type = (luci.http.formvalue("type") or ""):lower()
	local proto = (luci.http.formvalue("proto") or ""):lower()
	local reality = luci.http.formvalue("reality")
	local sid = luci.http.formvalue("sid")
	e.index = luci.http.formvalue("index")

	if sid and sid ~= "" and uci:get("shadowsocksr", sid) == "servers" then
		domain = uci:get("shadowsocksr", sid, "server") or domain
		port = tonumber(uci:get("shadowsocksr", sid, "server_port") or port or 0)
		transport = (uci:get("shadowsocksr", sid, "transport") or transport or ""):lower()
		wsPath = uci:get("shadowsocksr", sid, "ws_path") or wsPath
		host = uci:get("shadowsocksr", sid, "ws_host") or host
		tls_host = uci:get("shadowsocksr", sid, "tls_host") or tls_host
		tls = uci:get("shadowsocksr", sid, "tls") or tls
		type = (uci:get("shadowsocksr", sid, "type") or type or ""):lower()
		proto = (uci:get("shadowsocksr", sid, "v2ray_protocol") or proto or ""):lower()
		reality = uci:get("shadowsocksr", sid, "reality") or reality
	end

	local is_ip = domain and domain:match("^%d+%.%d+%.%d+%.%d+$")
	local probe_host = (tls_host ~= "" and tls_host) or (host ~= "" and host) or domain
	local is_reality = (reality == "1" or reality == "true")
	local prefers_handshake_latency = (type == "v2ray") and not is_reality

	-- 临时放行防火墙逻辑
	local use_nft = use_fw4_backend()
	local iret = false
	if domain then
		if use_nft then
			iret = luci.sys.call("nft add element inet ss_spec ss_spec_wan_ac { " .. domain .. " } 2>/dev/null") == 0
		else
			iret = luci.sys.call("ipset add ss_spec_wan_ac " .. domain .. " 2>/dev/null") == 0
		end
	end
	-- Hysteria2、TUIC 节点轻量 UDP 端口检测
	if proto:find("hysteria2") or type:find("hysteria2") or proto:find("tuic") or type:find("tuic") then
		local udp_cmd = string.format("nping --udp -c 1 -p %d %s 2>/dev/null", port, domain)
		local udp_raw = luci.sys.exec(udp_cmd) or ""
		local udp_rtt = udp_raw:match("Avg rtt:%s*([0-9.]+)ms")
		local udp_unreachable = udp_raw:match("[Pp]ort [Uu]nreachable") or udp_raw:match("ICMP")
		local udp_sent = udp_raw:match("Raw packets sent:%s*1")

		-- UDP 服务通常不会主动回包，未收到应答不等于端口不可用。
		-- 仅在出现明显的不可达迹象时标记 fail，其余视为轻量可达。
		e.socket = (udp_unreachable == nil) and (udp_sent ~= nil)
		e.ping = udp_rtt and normalize_ping_ms(udp_rtt) or nil

		if not e.ping then
			local icmp_cmd = string.format("ping -c 1 -W 1 %s 2>/dev/null | grep -o 'time=[0-9.]*' | cut -d= -f2", domain)
			e.ping = normalize_ping_ms(tonumber(luci.sys.exec(icmp_cmd)))
		end
		if not e.ping then
			e.ping = 0
		end
	elseif transport == "ws" then
		-- WebSocket 探测
		local result = ""
		local success = false
		local icmp_cmd = string.format("ping -c 1 -W 1 %s 2>/dev/null | grep -o 'time=[0-9.]*' | cut -d= -f2", domain)
		e.ping = normalize_ping_ms(tonumber(luci.sys.exec(icmp_cmd)))
		-- WebSocket 探测 (适用于域名，或带 SNI 的 IP)
		if not is_ip or probe_host ~= domain then
			local resolve_arg = ""
			local final_domain = probe_host
			if is_ip and probe_host and probe_host ~= "" then
				-- IP 模式下使用 --resolve 强制指定 SNI，解决 TLS 握手失败
				resolve_arg = string.format("--resolve '%s:%d:%s' ", probe_host, port, domain)
			end
			local prefix = (tls == '1') and "https://" or "http://"
			local address = prefix .. final_domain .. ':' .. port .. wsPath
			local cmd = string.format(
				"curl --http1.1 -m 2 -ksN -o /dev/null %s" ..
				"-w 'time_connect=%%{time_connect}\\nhttp_code=%%{http_code}' " ..
				"%s" ..
				"-H 'Connection: Upgrade' -H 'Upgrade: websocket' " ..
				"-H 'Sec-WebSocket-Key: SGVsbG8sIHdvcmxkIQ==' " ..
				"-H 'Sec-WebSocket-Version: 13' '%s'",
				resolve_arg,
				(probe_host and probe_host ~= "") and ("-H " .. luci.util.shellquote("Host: " .. probe_host) .. " ") or "",
				address
			)
			result = luci.sys.exec(cmd) or ""
			success = (string.match(result, "http_code=(%d+)") == "101")
		end
		-- 如果深度探测失败，或是不支持深测的纯 IP
		if not success then
			local socket = nixio.socket("inet", "stream")
			if socket then
				socket:setopt("socket", "rcvtimeo", 3)
				socket:setopt("socket", "sndtimeo", 3)
				success = socket:connect(domain, port)
				socket:close()
			end
			--luci.sys.exec(string.format("echo 'Node %s (ws) failed deep test, using TCP fallback' >> /tmp/ping.log", domain))
		end
		e.socket = success
		-- 延迟：优先 ping，再 curl，最后 nping tcp-connect
		if not e.ping then
			local ping_time = tonumber(string.match(result, "time_connect=(%d+.%d%d%d)"))
			local appconnect_time = tonumber(string.match(result, "time_appconnect=(%d+.%d%d%d)"))
			if appconnect_time and appconnect_time > 0 then
				e.ping = normalize_ping_ms(appconnect_time, 1000)
			elseif ping_time and ping_time > 0 then
				e.ping = normalize_ping_ms(ping_time, 1000)
			else
				e.ping = detect_tcp_connect_ms(domain, port) or 0
			end
		end
	else
		-- 3. 非 WebSocket 节点的探测逻辑 (TCP / ICMP / UDP)
		local socket = nixio.socket("inet", "stream")
		if socket then
			socket:setopt("socket", "rcvtimeo", 3)
			socket:setopt("socket", "sndtimeo", 3)
			e.socket = socket:connect(domain, port)
			socket:close()
		end

		if prefers_handshake_latency and (tls == "1" or tls_host ~= "" or proto == "vless" or proto == "vmess") then
			e.ping = detect_tls_handshake_ms(domain, port, "", probe_host, domain, false)
		end

		-- 延迟：优先真实握手，再 nping tcp-connect -> ping -> nping(udp)
		if not e.ping then
			if not is_reality then
				e.ping = detect_tcp_connect_ms(domain, port)
			end
		end
		if not e.ping then
			local icmp_cmd = string.format("ping -c 1 -W 1 %s 2>/dev/null | grep -o 'time=[0-9.]*' | cut -d= -f2", domain)
			e.ping = normalize_ping_ms(tonumber(luci.sys.exec(icmp_cmd)))
		end

		if not e.ping then
			local udp_cmd = string.format("nping --udp -c 1 -p %d %s 2>/dev/null | grep -o 'Avg rtt: [0-9.]*ms' | awk '{print $3}' | sed 's/ms//' | head -1", port, domain)
			local udp_res = luci.sys.exec(udp_cmd)
			if udp_res and udp_res ~= "" then
				local ping_num = tonumber(udp_res)
				if ping_num then e.ping = normalize_ping_ms(ping_num) end
			end
		end

		if (not e.ping or e.ping == 0) and domain and port > 0 then
			local schemes = { "https", "http" }
			for _, scheme in ipairs(schemes) do
				local connect_cmd = string.format(
					"curl -m 2 -ksS -o /dev/null -w 'time_connect=%%{time_connect}' %s://%s:%d 2>/dev/null",
					scheme, domain, port
				)
				local connect_res = luci.sys.exec(connect_cmd) or ""
				local connect_time = tonumber(connect_res:match("time_connect=([0-9.]+)"))
				if connect_time and connect_time > 0 then
					e.ping = normalize_ping_ms(connect_time, 1000)
					break
				end
			end
		end
	end

	-- 4. 清理防火墙规则
	if iret then
		if use_nft then
			luci.sys.call("nft delete element inet ss_spec ss_spec_wan_ac { " .. domain .. " } 2>/dev/null")
		else
			luci.sys.call("ipset del ss_spec_wan_ac " .. domain .. " 2>/dev/null")
		end
	end

	if sid and sid ~= "" then
		save_detect_cache_entry(sid, {
			server = domain or "",
			port = port or 0,
			type = type or "",
			proto = proto or "",
			socket = e.socket and true or false,
			ping = tonumber(e.ping) or 0,
			time = os.time()
		})
	end

	luci.http.prepare_content("application/json")
	luci.http.write_json(e)
end

function check_status()
	local e = {}
	local target = luci.http.formvalue("set") or ""
	if target == "google" then
		local code = luci.sys.exec("curl -m 5 -s -o /dev/null -w '%{http_code}' https://www.google.com/generate_204")
		e.ret = code == "204" and 0 or 1
	elseif target == "baidu" then
		e.ret = luci.sys.call("curl -m 3 -s -o /dev/null http://www.baidu.com")
	else
		e.ret = 1
	end
	luci.http.prepare_content("application/json")
	luci.http.write_json(e)
end

function refresh_data()
	local set = luci.http.formvalue("set")
	local retstring = loadstring("return " .. luci.sys.exec("/usr/bin/lua /usr/share/shadowsocksr/update.lua " .. set))()
	luci.http.prepare_content("application/json")
	luci.http.write_json(retstring)
end

function check_port()
	local retstring = "<br /><br />"
	local s
	local server_name = ""
	local uci = require "luci.model.uci".cursor()
	local use_nft = use_fw4_backend()

	uci:foreach("shadowsocksr", "servers", function(s)
		if s.type == "clash" then
			retstring = retstring .. string.format("<font><b style='color:gray'>[%s] Clash panel node.</b></font><br />", s.alias or s[".name"])
			return
		end
		if s.alias then
			server_name = s.alias
		elseif s.server and s.server_port then
			server_name = s.server .. ":" .. s.server_port
		end

		-- 临时加入 set
		local is_ipv6 = is_ipv6_address(s.server)
		local iret = false
		if not is_ipv6 then
			if use_nft then
				iret = luci.sys.call("nft add element inet ss_spec ss_spec_wan_ac { " .. s.server .. " } 2>/dev/null") == 0
			else
				iret = luci.sys.call("ipset add ss_spec_wan_ac " .. s.server .. " 2>/dev/null") == 0
			end
		end

		-- TCP 测试
		local socket = nixio.socket(is_ipv6 and "inet6" or "inet", "stream")
		socket:setopt("socket", "rcvtimeo", 3)
		socket:setopt("socket", "sndtimeo", 3)
		local ret = socket:connect(s.server, s.server_port)
		socket:close()

		if ret then
			retstring = retstring .. string.format("<font><b style='color:green'>[%s] OK.</b></font><br />", server_name)
		else
			retstring = retstring .. string.format("<font><b style='color:red'>[%s] Error.</b></font><br />", server_name)
		end

		-- 删除临时 set
		if iret then
			if use_nft then
				luci.sys.call("nft delete element inet ss_spec ss_spec_wan_ac { " .. s.server .. " } 2>/dev/null")
			else
				luci.sys.call("ipset del ss_spec_wan_ac " .. s.server)
			end
		end
	end)

	luci.http.prepare_content("application/json")
	luci.http.write_json({ret = retstring})
end

function act_reset()
	luci.sys.call("/etc/init.d/shadowsocksr reset >/dev/null 2>&1")
	luci.http.redirect(luci.dispatcher.build_url("admin", "services", "shadowsocksr"))
end

function act_restart()
	luci.sys.call("/etc/init.d/shadowsocksr restart > /dev/null 2>&1 &")
	luci.http.redirect(luci.dispatcher.build_url("admin", "services", "shadowsocksr"))
end

function act_delete()
	luci.sys.call("/etc/init.d/shadowsocksr restart > /dev/null 2>&1 &")
	luci.http.redirect(luci.dispatcher.build_url("admin", "services", "shadowsocksr", "servers"))
end

function get_log()
	luci.http.write(luci.sys.exec("[ -f '/var/log/ssrplus.log' ] && cat /var/log/ssrplus.log"))
end
	
function clear_log()
	luci.sys.call("echo '' > /var/log/ssrplus.log")
end

function create_backup()
	local backup_files = {
		"/etc/config/shadowsocksr",
		"/etc/ssrplus/*"
	}
	local date = os.date("%Y-%m-%d-%H-%M-%S")
	local tar_file = "/tmp/shadowsocksr-" .. date .. "-backup.tar.gz"
	nixio.fs.remove(tar_file)
	local cmd = "tar -czf " .. tar_file .. " " .. table.concat(backup_files, " ")
	luci.sys.call(cmd)
	luci.http.header("Content-Disposition", "attachment; filename=shadowsocksr-" .. date .. "-backup.tar.gz")
	luci.http.header("X-Backup-Filename", "shadowsocksr-" .. date .. "-backup.tar.gz")
	luci.http.prepare_content("application/octet-stream")
	luci.http.write(nixio.fs.readfile(tar_file))
	nixio.fs.remove(tar_file)
end

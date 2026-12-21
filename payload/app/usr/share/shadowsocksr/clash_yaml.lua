#!/usr/bin/lua

require "nixio"
require "nixio.fs"
require "luci.model.uci"

local ok_lyaml, lyaml = pcall(require, "lyaml")
if not ok_lyaml then
	io.stderr:write("lyaml_not_found\n")
	os.exit(2)
end

local uci = require "luci.model.uci".cursor()
local ok_jsonc, jsonc = pcall(require, "luci.jsonc")

local function read_file(path)
	local data = nixio.fs.readfile(path)
	if not data or data == "" then
		return nil
	end
	return data
end

local function write_file(path, data)
	return nixio.fs.writefile(path, data)
end

local function load_yaml(path)
	local raw = read_file(path)
	if not raw then
		return nil, "read_failed"
	end

	local ok, parsed = pcall(lyaml.load, raw)
	if not ok or type(parsed) ~= "table" then
		return nil, "parse_failed"
	end

	return parsed
end

local function dump_yaml(path, data)
	local ok, rendered = pcall(lyaml.dump, { data })
	if not ok or not rendered then
		return nil, "dump_failed"
	end

	write_file(path, rendered)
	return true
end

local function split_filter_words(text)
	local items = {}
	for part in tostring(text or ""):gmatch("[^/]+") do
		if part ~= "" then
			items[#items + 1] = part
		end
	end
	return items
end

local function trim(value)
	return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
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
	local rows = {}
	sid = trim(sid)
	if sid == "" then
		return rows
	end

	local csv_path = string.format("/etc/ssrplus/clash/%s.csv", sid)
	local raw = read_file(csv_path)
	if not raw or raw == "" then
		return rows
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
					rows[#rows + 1] = {
						enabled = cols[1],
						ip_addr = trim(cols[2] or ""),
						policy_group = trim(cols[3] or ""),
						remarks = trim(cols[4] or ""),
						client_mac = trim(cols[5] or "")
					}
				end
			end
		end
	end

	return rows
end

local function has_proxy_sections(doc)
	return type(doc.proxies) == "table" or type(doc["proxy-providers"]) == "table"
end

local function validate(path)
	local doc = load_yaml(path)
	if not doc then
		return false
	end
	return has_proxy_sections(doc)
end

local function filter(path, filter_words)
	local doc, err = load_yaml(path)
	if not doc then
		io.stderr:write(err or "parse_failed", "\n")
		return false
	end

	local words = split_filter_words(filter_words)
	if #words == 0 then
		return true
	end

	local removed = {}
	local proxies = {}
	for _, proxy in ipairs(doc.proxies or {}) do
		local name = tostring(proxy.name or "")
		local matched = false
		for _, word in ipairs(words) do
			if name:find(word, 1, true) then
				matched = true
				removed[name] = true
				break
			end
		end
		if not matched then
			proxies[#proxies + 1] = proxy
		end
	end
	doc.proxies = proxies

	for _, group in ipairs(doc["proxy-groups"] or {}) do
		if type(group.proxies) == "table" then
			local kept = {}
			for _, name in ipairs(group.proxies) do
				if not removed[tostring(name)] then
					kept[#kept + 1] = name
				end
			end
			group.proxies = kept
		end
	end

	local count = 0
	for _ in pairs(removed) do
		count = count + 1
	end

	dump_yaml(path, doc)
	io.stdout:write(tostring(count), "\n")
	return true
end

local function deep_merge(dst, src)
	if type(dst) ~= "table" or type(src) ~= "table" then
		return src
	end

	for k, v in pairs(src) do
		if type(v) == "table" and type(dst[k]) == "table" then
			dst[k] = deep_merge(dst[k], v)
		else
			dst[k] = v
		end
	end

	return dst
end

local function strip_runtime_conflicts(doc)
	doc.tun = nil
	doc.listeners = nil
	doc["redir-port"] = nil
	doc["tproxy-port"] = nil
	doc["socks-port"] = nil
	doc["mixed-port"] = nil
	doc.port = nil
	doc["external-controller"] = nil
	doc.secret = nil
	doc.authentication = nil
	doc["allow-lan"] = nil
	if type(doc.dns) == "table" then
		doc.dns["fake-ip-range"] = nil
		doc.dns["fake-ip-filter"] = nil
	end
end

local function group_requires_candidates(group)
	local gtype = tostring(group and group.type or ""):lower()
	return gtype == "select"
		or gtype == "fallback"
		or gtype == "load-balance"
		or gtype == "url-test"
		or gtype == "relay"
end

local function has_nonempty_sequence(value)
	return type(value) == "table" and next(value) ~= nil
end

local function fill_empty_proxy_groups(doc)
	local changed = 0
	for _, group in ipairs(doc["proxy-groups"] or {}) do
		if type(group) == "table"
			and group_requires_candidates(group)
			and not has_nonempty_sequence(group.proxies)
			and not has_nonempty_sequence(group.use)
		then
			group.proxies = { "DIRECT" }
			changed = changed + 1
		end
	end
	return changed
end

-- ---------------------------------------------------------------------------
-- 自动切换：给每个 select 组挂一个 url-test 影子组
--
-- 机场订阅里几乎清一色是 select（手动选择）组：选中的那个节点即使断了、慢了，
-- mihomo 也不会替你换一个。真正会自动挑节点的是 url-test（自动选最快）。
--
-- 开启后，为每个 select 组生成一个「成员相同」的 url-test 影子组，放回原组的
-- 成员列表里。面板上选它就交给 mihomo 自动；继续手选任意节点也照旧，两头都不丢。
-- ---------------------------------------------------------------------------

local URLTEST_DEFAULT_URL = "https://www.gstatic.com/generate_204"
local AUTOSELECT_PREFIX = "♻️ "

-- url-test 里不能出现的东西：它们要么不是节点，要么永远「最快」
local NON_SELECTABLE_TYPES = {
	direct = true, reject = true, ["reject-drop"] = true,
	pass = true, dns = true, compat = true, ssh = true
}
local RESERVED_NAMES = { DIRECT = true, REJECT = true, PASS = true, GLOBAL = true }

-- 订阅里的「伪节点」：显示剩余流量 / 到期时间，本地秒回，混进去必被选中
local INFO_NAME_PATTERNS = {
	"^traffic[%s:：]", "^expire[%s:：]", "^剩余流量", "^到期",
	"^套餐", "^官网", "^公告", "^节点", "^tg群", "^群"
}

local function urlencode(str)
	return (tostring(str):gsub("[^%w%-_%.~]", function(ch)
		return string.format("%%%02X", string.byte(ch))
	end))
end

-- 判断某个成员能不能进 url-test 组
local function selectable_member(name, proxy_types)
	if RESERVED_NAMES[name] then
		return false
	end
	local ptype = proxy_types[name]
	if ptype ~= "" and NON_SELECTABLE_TYPES[ptype] then
		return false
	end
	local lower = name:lower()
	for _, pattern in ipairs(INFO_NAME_PATTERNS) do
		if lower:find(pattern) then
			return false
		end
	end
	return true
end

local function uci_subscribe_option(option, default)
	local value = uci:get_first("shadowsocksr", "server_subscribe", option)
	if value == nil or value == "" then
		return default
	end
	return value
end

local function get_urltest_options()
	if tostring(uci_subscribe_option("mihomo_urltest", "0")) ~= "1" then
		return nil
	end

	local url = tostring(uci_subscribe_option("mihomo_urltest_url", ""))
	if url == "" then
		url = tostring(uci_subscribe_option("url_test_url", ""))
	end
	if url == "" then
		url = URLTEST_DEFAULT_URL
	end

	local interval = tonumber(uci_subscribe_option("mihomo_urltest_interval", "300")) or 300
	if interval < 30 then
		interval = 30
	end

	local tolerance = tonumber(uci_subscribe_option("mihomo_urltest_tolerance", "50")) or 50
	if tolerance < 0 then
		tolerance = 0
	end

	return { url = url, interval = interval, tolerance = tolerance }
end

local function collect_proxy_names(doc)
	local names = {}
	for _, proxy in ipairs(doc.proxies or {}) do
		if type(proxy) == "table" then
			local name = tostring(proxy.name or "")
			if name ~= "" then
				names[name] = true
			end
		end
	end
	return names
end

local function collect_group_types(doc)
	local types = {}
	for _, group in ipairs(doc["proxy-groups"] or {}) do
		if type(group) == "table" then
			local name = tostring(group.name or "")
			if name ~= "" then
				types[name] = tostring(group.type or ""):lower()
			end
		end
	end
	return types
end

local function collect_used_names(doc)
	local used = {}
	for name in pairs(collect_proxy_names(doc)) do
		used[name] = true
	end
	for name in pairs(collect_group_types(doc)) do
		used[name] = true
	end
	return used
end

local function make_unique_name(base, used)
	local name = tostring(base or "")
	if name == "" then
		name = "Proxy Group"
	end
	if not used[name] then
		used[name] = true
		return name
	end
	local index = 2
	while used[name .. " " .. index] do
		index = index + 1
	end
	local unique = name .. " " .. index
	used[unique] = true
	return unique
end

local function collect_proxy_types(doc)
	local types = {}
	for _, proxy in ipairs(doc.proxies or {}) do
		if type(proxy) == "table" then
			local name = tostring(proxy.name or "")
			if name ~= "" then
				types[name] = tostring(proxy.type or ""):lower()
			end
		end
	end
	return types
end

-- ---------------------------------------------------------------------------
-- 为每个 select 组生成「成员相同」的 url-test 影子组，放回原组成员列表首位。
-- 返回：注入个数、映射表 { {group=原组名, target=影子组名} }
-- ---------------------------------------------------------------------------
local function inject_autoselect_groups(doc)
	if not get_urltest_options() then
		return 0, {}
	end

	local groups = doc["proxy-groups"]
	if type(groups) ~= "table" or #groups == 0 then
		return 0, {}
	end

	local urltest = get_urltest_options()
	local proxy_types = collect_proxy_types(doc)
	local used = collect_used_names(doc)
	local added = {}
	local mapping = {}

	for _, group in ipairs(groups) do
		if type(group) == "table"
			and tostring(group.type or ""):lower() == "select"
			and type(group.proxies) == "table"
			and not has_nonempty_sequence(group.use)
		then
			local self_name = tostring(group.name or "")
			local members = {}
			for _, member in ipairs(group.proxies) do
				local name = tostring(member or "")
				if name ~= "" and name ~= self_name and selectable_member(name, proxy_types) then
					members[#members + 1] = name
				end
			end
			-- 只剩一个候选就没得「自动」了
			if #members >= 2 then
				local shadow = {
					name = make_unique_name(AUTOSELECT_PREFIX .. self_name, used),
					type = "url-test",
					url = urltest.url,
					interval = urltest.interval,
					tolerance = urltest.tolerance,
					proxies = members
				}
				added[#added + 1] = shadow
				mapping[#mapping + 1] = { group = self_name, target = shadow.name }
				table.insert(group.proxies, 1, shadow.name)
			end
		end
	end

	if #added == 0 then
		return 0, {}
	end

	-- 影子组排在最前，面板里一眼能看到
	local result = {}
	for _, group in ipairs(added) do
		result[#result + 1] = group
	end
	for _, group in ipairs(groups) do
		result[#result + 1] = group
	end
	doc["proxy-groups"] = result

	return #added, mapping
end

-- ---------------------------------------------------------------------------
-- 自定义节点组
--
-- 机场给的分组是按地区/流媒体切好的，用户真正想用的组合（比如「只留这 5 个
-- 最快的香港节点」）订阅里没有。这里让用户自己在面板上勾节点，存成一行文本，
-- 每次生成运行时配置时额外插一个代理组进去。
--
-- 存节点名而不是节点本身：订阅一更新，节点参数全变，只有名字还算稳定。
-- 而且匹配用「关键字包含」而不是全等——订阅里 `🇭🇰 Hong Kong | 07` 的编号每次
-- 都可能变，写死全等的话下次更新就空了，写关键字 `hong kong` 就一直命中。
-- ---------------------------------------------------------------------------

local CUSTOM_GROUPS_FILE = "/etc/ssrplus/custom_groups.conf"

local function split_tabs(line)
	local fields = {}
	for field in tostring(line):gmatch("[^\t]+") do
		fields[#fields + 1] = field
	end
	return fields
end

-- 每行：<组名> \t <select|url-test> \t <关键字1,关键字2,...>
local function read_custom_group_defs()
	local data = nixio.fs.readfile(CUSTOM_GROUPS_FILE)
	if not data or data == "" then
		return {}
	end
	local defs = {}
	for line in tostring(data):gmatch("[^\r\n]+") do
		local fields = split_tabs(line)
		local name = trim(fields[1] or "")
		if name ~= "" then
			local gtype = tostring(fields[2] or ""):lower()
			-- 认得 url-test / fallback，其它一律当 select，写错了也不至于生成坏配置
			if gtype ~= "url-test" and gtype ~= "fallback" then
				gtype = "select"
			end
			local keywords = {}
			for word in tostring(fields[3] or ""):gmatch("[^,]+") do
				local key = trim(word)
				if key ~= "" then
					keywords[#keywords + 1] = key:lower()
				end
			end
			if #keywords > 0 then
				defs[#defs + 1] = { name = name, type = gtype, keywords = keywords }
			end
		end
	end
	return defs
end

-- 返回：注入个数、因没匹配到任何节点而跳过的组数
local function inject_custom_groups(doc)
	local defs = read_custom_group_defs()
	if #defs == 0 then
		return 0, 0
	end

	local proxy_types = collect_proxy_types(doc)
	local candidates = {}
	for _, proxy in ipairs(doc.proxies or {}) do
		if type(proxy) == "table" then
			local name = tostring(proxy.name or "")
			if name ~= "" and selectable_member(name, proxy_types) then
				candidates[#candidates + 1] = name
			end
		end
	end
	if #candidates == 0 then
		return 0, #defs
	end

	local used = collect_used_names(doc)
	local urltest = get_urltest_options()
	-- 没开自动切换时用内置默认参数，保证 url-test 组照样能建起来
	if not urltest then
		urltest = { url = URLTEST_DEFAULT_URL, interval = 300, tolerance = 50 }
	end

	local added = {}
	local empty = 0
	for _, def in ipairs(defs) do
		local members = {}
		for _, name in ipairs(candidates) do
			local lower = name:lower()
			for _, key in ipairs(def.keywords) do
				if lower:find(key, 1, true) then
					members[#members + 1] = name
					break
				end
			end
		end
		-- 空组会让 mihomo 直接拒绝整份配置，宁可跳过
		if #members == 0 then
			empty = empty + 1
		else
			local group = {
				name = make_unique_name(def.name, used),
				type = def.type,
				proxies = members
			}
			if def.type ~= "select" then
				group.url = urltest.url
				group.interval = urltest.interval
				group.tolerance = urltest.tolerance
			end
			added[#added + 1] = group
		end
	end

	if #added == 0 then
		return 0, empty
	end

	local groups = type(doc["proxy-groups"]) == "table" and doc["proxy-groups"] or {}
	local result = {}
	for _, group in ipairs(added) do
		result[#result + 1] = group
	end
	for _, group in ipairs(groups) do
		result[#result + 1] = group
	end
	doc["proxy-groups"] = result

	return #added, empty
end

-- ---------------------------------------------------------------------------
-- 域名嗅探：让订阅里的域名规则真的生效
--
-- ssr-plus 走的是 redir/tproxy（nat 重定向）：客户端先把域名解析成 IP，再把包
-- 丢过来，所以 mihomo 拿到连接时目标**只有 IP，没有域名**。
--
-- 后果很严重：订阅里几千条 DOMAIN-SUFFIX 规则一条都匹配不上，整份规则表退化成
-- 「GEOIP,CN 直连 + MATCH 兜底」两条。用户在面板上给某个组选了节点，也只对
-- 「没被 GEOIP,CN 捞走」的域名有效 —— 比如某网盘域名解析到腾讯云海外 IP，先被
-- GeoIP 判成国内直连，选香港美国全部白搭。
--
-- sniffer.parse-pure-ip 就是让 mihomo 对「纯 IP 连接」也去嗅探 TLS SNI / HTTP
-- Host，把域名还原出来再匹配规则。默认 false，必须显式打开。
-- ---------------------------------------------------------------------------

local function enforce_sniffer(doc)
	if type(doc.sniffer) ~= "table" then
		doc.sniffer = {}
	end
	local sniffer = doc.sniffer
	sniffer.enable = true
	sniffer["parse-pure-ip"] = true
	sniffer["force-dns-mapping"] = true
	sniffer["override-destination"] = true

	local sniff = type(sniffer.sniff) == "table" and sniffer.sniff or {}
	sniffer.sniff = sniff

	-- 订阅里常见把 HTTP 的端口也抄成 443，这里按协议纠正过来
	local tls = type(sniff.TLS) == "table" and sniff.TLS or {}
	tls.ports = { 443, 8443 }
	tls["override-destination"] = true
	sniff.TLS = tls

	local http = type(sniff.HTTP) == "table" and sniff.HTTP or {}
	http.ports = { 80, 8080 }
	http["override-destination"] = true
	sniff.HTTP = http

	return true
end

-- ---------------------------------------------------------------------------
-- 自定义分流规则
--
-- 订阅自带的规则是机场按自己的偏好切的，改不动。碰到「域名规则失效」「某个服务
-- 被 GeoIP 误判成国内」这类事，需要一个自己能插规则的地方。
--
-- /etc/ssrplus/split_rules.conf（面板「分流规则」页签按列表顺序生成）与
-- /etc/ssrplus/custom_rules.conf（手写规则）合在一起读，一行一条 Clash 原生规则
-- （# 注释、空行忽略），原样插到 rules 的**最前面**，优先级压过订阅里的全部规则；
-- 分流规则排在前面，手写规则紧随其后：
--
--   DOMAIN,access.mypikpak.com,Proxies
--   DOMAIN-SUFFIX,mypikpak.com,Proxies
--   DOMAIN-KEYWORD,dl-a10b-,DIRECT
--   DOMAIN-SUFFIX,example.com,REJECT
--
-- 目标策略必须是真实存在的代理组/节点（或 DIRECT/REJECT/PASS 这类内置策略）：
-- 指向不存在的组会让 mihomo 直接拒绝整份配置，所以校验不过的一律跳过。
-- ---------------------------------------------------------------------------

local CUSTOM_RULES_FILE = "/etc/ssrplus/custom_rules.conf"
-- 面板「分流规则」页签生成的有序规则（先读它，再读手写 custom_rules.conf）
local SPLIT_RULES_FILE = "/etc/ssrplus/split_rules.conf"

local BUILTIN_POLICIES = {
	DIRECT = true, REJECT = true, ["REJECT-DROP"] = true,
	PASS = true, ["PASS-RULE"] = true, GLOBAL = true, COMPATIBLE = true
}

-- 这两类的写法是 MATCH,<策略>，没有参数段
local POLICY_AT_INDEX_2 = { MATCH = true, FINAL = true }

local function append_custom_rule_lines(lines, seen, path)
	local data = nixio.fs.readfile(path)
	if not data or data == "" then
		return
	end
	for line in tostring(data):gmatch("[^\r\n]+") do
		local text = trim(line)
		if text ~= "" and text:sub(1, 1) ~= "#" and not seen[text] then
			seen[text] = true
			lines[#lines + 1] = text
		end
	end
end

local function read_custom_rule_lines()
	local lines = {}
	local seen = {}
	append_custom_rule_lines(lines, seen, SPLIT_RULES_FILE)
	append_custom_rule_lines(lines, seen, CUSTOM_RULES_FILE)
	return lines
end

-- 返回：插入条数、因目标策略不存在而跳过的条数
local function inject_custom_rules(doc)
	local lines = read_custom_rule_lines()
	if #lines == 0 then
		return 0, 0
	end

	local valid = {}
	for name in pairs(BUILTIN_POLICIES) do
		valid[name] = true
	end
	for _, proxy in ipairs(doc.proxies or {}) do
		if type(proxy) == "table" and proxy.name and proxy.name ~= "" then
			valid[tostring(proxy.name)] = true
		end
	end
	for _, group in ipairs(doc["proxy-groups"] or {}) do
		if type(group) == "table" and group.name and group.name ~= "" then
			valid[tostring(group.name)] = true
		end
	end

	local accepted = {}
	local skipped = 0
	for _, text in ipairs(lines) do
		local fields = {}
		for part in tostring(text):gmatch("[^,]+") do
			fields[#fields + 1] = trim(part)
		end

		local rtype = tostring(fields[1] or ""):upper()
		local policy = POLICY_AT_INDEX_2[rtype] and fields[2] or fields[3]
		if rtype == "" or not policy or policy == "" or not valid[policy] then
			skipped = skipped + 1
		else
			accepted[#accepted + 1] = text
		end
	end

	if #accepted == 0 then
		return 0, skipped
	end

	local injected = {}
	for _, text in ipairs(accepted) do
		injected[text] = true
	end

	local result = {}
	for _, text in ipairs(accepted) do
		result[#result + 1] = text
	end
	for _, rule in ipairs(doc.rules or {}) do
		-- 和自定义规则逐字重复的，保留自定义那份（顺序上它已经在前面了）
		if not injected[tostring(rule or "")] then
			result[#result + 1] = rule
		end
	end
	doc.rules = result

	return #accepted, skipped
end

-- 把 group -> 影子组 的对应关系写成 TSV，供 init.d 在启动后调用 API 应用。
-- 三列：<urlencoded 原组名> \t <urlencoded 影子组名> \t <影子组原名>
local function write_autoselect_map(output_path, mapping)
	if type(mapping) ~= "table" or #mapping == 0 then
		return 0
	end
	if tostring(uci_subscribe_option("mihomo_autoselect_apply", "1")) ~= "1" then
		return 0
	end

	local dir = tostring(output_path):match("^.*/") or ""
	local lines = {}
	for _, item in ipairs(mapping) do
		lines[#lines + 1] = table.concat({
			urlencode(item.group),
			urlencode(item.target),
			item.target
		}, "\t")
	end
	write_file(dir .. "autoselect.map", table.concat(lines, "\n") .. "\n")
	return #mapping
end

local function strip_incompatible_script_rules(doc)
	local kept = {}
	local removed = 0
	local has_script_rule = false

	for _, rule in ipairs(doc.rules or {}) do
		local text = tostring(rule or "")
		if text:match("^SCRIPT,") then
			removed = removed + 1
		else
			kept[#kept + 1] = rule
			if text:match("^SCRIPT,") then
				has_script_rule = true
			end
		end
	end

	if removed > 0 then
		doc.rules = kept
	end

	if not has_script_rule then
		doc.script = nil
	end

	return removed
end

local function prepare(input_path, output_path)
	local doc, err = load_yaml(input_path)
	if not doc then
		io.stderr:write(err or "parse_failed", "\n")
		return false
	end
	if not has_proxy_sections(doc) then
		io.stderr:write("missing_proxy_sections\n")
		return false
	end

	strip_runtime_conflicts(doc)
	enforce_sniffer(doc)
	local filled_groups = fill_empty_proxy_groups(doc)
	local stripped_rules = strip_incompatible_script_rules(doc)
	local custom_groups, custom_empty = inject_custom_groups(doc)
	local custom_rules, custom_rules_skipped = inject_custom_rules(doc)
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end

	write_file(output_path, rendered)
	io.stdout:write(string.format(
		"filled_groups=%d stripped_script_rules=%d injected_custom=%d custom_empty=%d custom_rules=%d custom_rules_skipped=%d\n",
		filled_groups, stripped_rules, custom_groups, custom_empty, custom_rules, custom_rules_skipped))
	return true
end

local function merge(raw_path, overlay_path, output_path)
	local raw_doc, raw_err = load_yaml(raw_path)
	if not raw_doc then
		io.stderr:write(raw_err or "parse_failed", "\n")
		return false
	end

	local overlay_doc, overlay_err = load_yaml(overlay_path)
	if not overlay_doc then
		io.stderr:write(overlay_err or "parse_failed", "\n")
		return false
	end

	strip_runtime_conflicts(raw_doc)
	-- 在规则匹配之前：先保证域名能被嗅探出来，否则下面注入的域名规则一样是摆设
	enforce_sniffer(raw_doc)
	local filled_groups = fill_empty_proxy_groups(raw_doc)
	local stripped_rules = strip_incompatible_script_rules(raw_doc)
	local injected_groups, autoselect_mapping = inject_autoselect_groups(raw_doc)
	-- 放在影子组之后：自定义组不该再被自动挂一层影子组
	local custom_groups, custom_empty = inject_custom_groups(raw_doc)
	-- 再往后：自定义规则允许指向自定义组，所以得等组都建好
	local custom_rules, custom_rules_skipped = inject_custom_rules(raw_doc)
	local merged = deep_merge(raw_doc, overlay_doc)
	local ok, rendered = pcall(lyaml.dump, { merged })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end

	write_file(output_path, rendered)
	local injected_applied = write_autoselect_map(output_path, autoselect_mapping)
	io.stdout:write(string.format(
		"filled_groups=%d stripped_script_rules=%d injected_autoselect=%d injected_applied=%d injected_custom=%d custom_empty=%d custom_rules=%d custom_rules_skipped=%d\n",
		filled_groups, stripped_rules, injected_groups, injected_applied, custom_groups, custom_empty,
		custom_rules, custom_rules_skipped))
	return true
end

local function append_client_policy_rules(runtime_path, sid)
	local doc, err = load_yaml(runtime_path)
	if not doc then
		io.stderr:write(err or "parse_failed", "\n")
		return false
	end

	local valid_policies = {}
	for _, proxy in ipairs(doc.proxies or {}) do
		if type(proxy) == "table" and proxy.name and proxy.name ~= "" then
			valid_policies[tostring(proxy.name)] = true
		end
	end
	for _, group in ipairs(doc["proxy-groups"] or {}) do
		if type(group) == "table" and group.name and group.name ~= "" then
			valid_policies[tostring(group.name)] = true
		end
	end

	local custom_rules = {}
	for _, section in ipairs(read_clash_client_rules_csv(sid)) do
		if tostring(section.enabled or "0") == "1" then
			local ip_addr = tostring(section.ip_addr or "")
			local policy_group = tostring(section.policy_group or "")
			if ip_addr ~= "" and policy_group ~= "" and valid_policies[policy_group] then
				if not ip_addr:find("/", 1, true) then
					ip_addr = ip_addr .. "/32"
				end
				custom_rules[#custom_rules + 1] = string.format("SRC-IP-CIDR,%s,%s", ip_addr, policy_group)
			end
		end
	end

	if #custom_rules == 0 then
		io.stdout:write("client_rules=0\n")
		return true
	end

	local existing_rules = {}
	for _, rule in ipairs(doc.rules or {}) do
		local text = tostring(rule or "")
		if not text:match("^SRC%-IP%-CIDR,") then
			existing_rules[#existing_rules + 1] = rule
		end
	end

	doc.rules = {}
	for _, rule in ipairs(custom_rules) do
		doc.rules[#doc.rules + 1] = rule
	end
	for _, rule in ipairs(existing_rules) do
		doc.rules[#doc.rules + 1] = rule
	end

	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end

	write_file(runtime_path, rendered)
	io.stdout:write(string.format("client_rules=%d\n", #custom_rules))
	return true
end

local function bool_enabled(value)
	return value == "1" or value == 1 or value == true or value == "true"
end

local function split_csv(value)
	local items = {}
	for part in tostring(value or ""):gmatch("[^,%s]+") do
		items[#items + 1] = part
	end
	return items
end

local function get_server_field(sid, option, default)
	local value = uci:get("shadowsocksr", sid, option)
	if value == nil or value == "" then
		return default
	end
	return value
end

local function ipv6_enabled()
	return uci:get_first("shadowsocksr", "global", "ipv6_support", "0") == "1"
end

local function get_filter_aaaa()
	if ipv6_enabled() then return "0" end
	local value = uci:get_first("shadowsocksr", "global", "filter_aaaa", "1")
	if value == nil or value == "" then
		value = uci:get_first("shadowsocksr", "global", "mosdns_ipv6", "1")
	end
	return value
end

local function build_tuic_runtime_doc(sid, local_port, socks_port, mode)
	local server = get_server_field(sid, "server", "")
	local server_port = tonumber(get_server_field(sid, "server_port", "0")) or 0
	local tuic_ip = get_server_field(sid, "tuic_ip", "")
	local tls_host = get_server_field(sid, "tls_host", "")
	local ipstack_prefer = get_server_field(sid, "ipstack_prefer", "")
	local dns_mode = uci:get_first("shadowsocksr", "global", "pdnsd_enable", "0")

	local proxy = {
		name = sid,
		type = "tuic",
		server = server,
		port = server_port,
		uuid = get_server_field(sid, "tuic_uuid", ""),
		password = get_server_field(sid, "tuic_passwd", ""),
		["udp-relay-mode"] = get_server_field(sid, "udp_relay_mode", "native"),
		["congestion-controller"] = get_server_field(sid, "congestion_control", "cubic"),
		["skip-cert-verify"] = bool_enabled(get_server_field(sid, "insecure", "0")),
		["disable-sni"] = bool_enabled(get_server_field(sid, "disable_sni", "0")),
		["reduce-rtt"] = bool_enabled(get_server_field(sid, "zero_rtt_handshake", "0"))
	}

	if tuic_ip ~= "" then
		proxy.ip = tuic_ip
	end
	if tls_host ~= "" then
		proxy.sni = tls_host
	end

	local alpn = split_csv(get_server_field(sid, "tuic_alpn", ""))
	if #alpn > 0 then
		proxy.alpn = alpn
	end

	local heartbeat = tonumber(get_server_field(sid, "heartbeat", "0"))
	if heartbeat and heartbeat > 0 then
		proxy["heartbeat-interval"] = heartbeat * 1000
	end

	local timeout = tonumber(get_server_field(sid, "timeout", "0"))
	if timeout and timeout > 0 then
		proxy["request-timeout"] = timeout * 1000
	end

	local max_udp_packet_size = tonumber(get_server_field(sid, "tuic_max_package_size", "0"))
	if max_udp_packet_size and max_udp_packet_size > 0 then
		proxy["max-udp-relay-packet-size"] = max_udp_packet_size
	end

	if ipstack_prefer ~= "" then
		proxy["ip-version"] = ipstack_prefer == "v6first" and "ipv6-prefer" or "ipv4-prefer"
	end

	local listen_port = tonumber(local_port)
	local socks_listen = tonumber(socks_port)

	local doc = {
		["allow-lan"] = true,
		["bind-address"] = ipv6_enabled() and "*" or "0.0.0.0",
		ipv6 = ipv6_enabled(),
		mode = "rule",
		["log-level"] = "silent",
		["find-process-mode"] = "off",
		["unified-delay"] = true,
		["tcp-concurrent"] = true,
		["routing-mark"] = 255,
		proxies = { proxy },
		["proxy-groups"] = {
			{
				name = "PROXY",
				type = "select",
				proxies = { sid }
			}
		},
		rules = { "MATCH,PROXY" },
		tun = { enable = false },
		profile = { ["store-selected"] = true },
		dns = {
			enable = dns_mode == "7",
			["enhanced-mode"] = "redir-host",
			listen = "127.0.0.1:5335",
			ipv6 = get_filter_aaaa() ~= "1"
		}
	}

	if mode == "socks" then
		doc["socks-port"] = listen_port
	else
		doc["redir-port"] = listen_port
		doc["tproxy-port"] = listen_port
		if socks_listen and socks_listen > 0 then
			doc["socks-port"] = socks_listen
		end
	end

	if doc["socks-port"] and doc["socks-port"] > 0 then
		local socks5_auth = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_auth", "noauth")
		if socks5_auth == "password" then
			local socks5_user = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_user", "")
			local socks5_pass = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_pass", "")

			if socks5_user == "" or socks5_pass == "" then
				io.stderr:write("警告：SOCKS5 代理未完整配置用户名或密码，已自动降级为无认证模式 (noauth)！\n")
			else
				doc["authentication"] = {
					string.format("%s:%s", socks5_user, socks5_pass)
				}
			end
		end
	end


	return doc
end

local function generate_tuic_runtime(sid, output_path, local_port, socks_port, mode)
	local doc = build_tuic_runtime_doc(sid, local_port, socks_port, mode)
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end
	write_file(output_path, rendered)
	return true
end

local function parse_plugin_opts(value)
	local result = {}
	for part in tostring(value or ""):gmatch("[^;]+") do
		local key, val = part:match("^%s*([^=]+)=?(.*)%s*$")
		if key and key ~= "" then
			result[key] = val or ""
		end
	end
	return result
end

local function split_host_port(value)
	local text = tostring(value or "")
	if text == "" then
		return "", ""
	end
	local host, port = text:match("^%[(.-)%]:(%d+)$")
	if host and port then
		return host, port
	end
	host, port = text:match("^(.-):(%d+)$")
	if host and port then
		return host, port
	end
	return text, ""
end

local function bool_default(value, default)
	if value == nil or value == "" then
		return default
	end
	return bool_enabled(value)
end

local function number_or_nil(value)
	if value == nil or value == "" then
		return nil
	end
	return tonumber(value)
end

local function string_or_nil(value)
	if value == nil or value == "" then
		return nil
	end
	return tostring(value)
end

local build_shadowsocks_plugin

local function first_nonempty(...)
	for i = 1, select("#", ...) do
		local value = select(i, ...)
		if value ~= nil and value ~= "" then
			return value
		end
	end
	return nil
end

local function split_alpn(value)
	local items = {}
	for part in tostring(value or ""):gmatch("[^,;|%s]+") do
		items[#items + 1] = part
	end
	return items
end

local function parse_wireguard_reserved(sid)
	local raw = get_server_field(sid, "reserved", nil)
	local values = {}
	local bytes = {}

	if raw == nil or raw == "" then
		return nil
	end
	if type(raw) == "table" then
		values = raw
	else
		values = { raw }
	end
	for _, item in ipairs(values) do
		local text = tostring(item or "")
		if text ~= "" then
			if not text:match("[^%d,]+") then
				for byte in text:gmatch("%d+") do
					bytes[#bytes + 1] = tonumber(byte)
				end
			else
				local decoded = nixio.bin.b64decode(text)
				if decoded then
					for i = 1, #decoded do
						bytes[#bytes + 1] = decoded:byte(i)
					end
				end
			end
		end
	end
	return #bytes > 0 and bytes or nil
end

local function split_local_addresses(value)
	local items = {}
	if type(value) == "table" then
		for _, item in ipairs(value) do
			if item and item ~= "" then
				items[#items + 1] = tostring(item)
			end
		end
	elseif value and value ~= "" then
		for item in tostring(value):gmatch("[^,%s]+") do
			items[#items + 1] = item
		end
	end
	return items
end

local function split_wireguard_addresses(value)
	local ip, ipv6
	for _, item in ipairs(split_local_addresses(value)) do
		if item:find(":", 1, true) then
			ipv6 = ipv6 or item
		else
			ip = ip or item
		end
	end
	return ip, ipv6
end

local function apply_v2ray_tls_options(proxy, sid)
	local tls = get_server_field(sid, "tls", "0")
	local reality = get_server_field(sid, "reality", "0")
	if tls ~= "1" and reality ~= "1" then
		return
	end

	proxy.tls = true
	proxy.servername = string_or_nil(get_server_field(sid, "tls_host", ""))
	proxy["client-fingerprint"] = string_or_nil(get_server_field(sid, "fingerprint", ""))
	proxy.fingerprint = string_or_nil(get_server_field(sid, "tls_CertSha", ""))
	proxy["skip-cert-verify"] = bool_enabled(get_server_field(sid, "insecure", "0"))

	local alpn = split_alpn(get_server_field(sid, "tls_alpn", ""))
	if #alpn > 0 then
		proxy.alpn = alpn
	end

	if reality == "1" then
		proxy["reality-opts"] = {
			["public-key"] = string_or_nil(get_server_field(sid, "reality_publickey", "")),
			["short-id"] = string_or_nil(get_server_field(sid, "reality_shortid", "")),
			["support-x25519mlkem768"] = bool_enabled(get_server_field(sid, "enable_mldsa65verify", "0"))
		}
	end

	if get_server_field(sid, "enable_ech", "0") == "1" then
		proxy["ech-opts"] = {
			enable = true,
			config = string_or_nil(get_server_field(sid, "ech_config", ""))
		}
	end
end

local function apply_trojan_tls_options(proxy, sid)
	proxy.sni = string_or_nil(get_server_field(sid, "tls_host", ""))
	proxy["client-fingerprint"] = string_or_nil(get_server_field(sid, "fingerprint", ""))
	proxy.fingerprint = string_or_nil(get_server_field(sid, "tls_CertSha", ""))
	proxy["skip-cert-verify"] = bool_enabled(get_server_field(sid, "insecure", "0"))

	local alpn = split_alpn(get_server_field(sid, "tls_alpn", ""))
	if #alpn > 0 then
		proxy.alpn = alpn
	end

	if get_server_field(sid, "reality", "0") == "1" then
		proxy["reality-opts"] = {
			["public-key"] = string_or_nil(get_server_field(sid, "reality_publickey", "")),
			["short-id"] = string_or_nil(get_server_field(sid, "reality_shortid", ""))
		}
	end
end

-- Xray camel → mihomo kebab（反向字段表）
local XHTTP_FIELD_MAP = {
	headers               = "headers",
	xPaddingBytes         = "x-padding-bytes",
	noGRPCHeader          = "no-grpc-header",
	xPaddingObfsMode      = "x-padding-obfs-mode",
	xPaddingKey           = "x-padding-key",
	xPaddingHeader        = "x-padding-header",
	xPaddingPlacement     = "x-padding-placement",
	xPaddingMethod        = "x-padding-method",
	uplinkHTTPMethod      = "uplink-http-method",
	sessionIDPlacement    = "session-placement",
	sessionIDKey          = "session-key",
	sessionIDTable        = "session-table",
	sessionIDLength       = "session-length",
	seqPlacement          = "seq-placement",
	seqKey                = "seq-key",
	uplinkDataPlacement   = "uplink-data-placement",
	uplinkDataKey         = "uplink-data-key",
	uplinkChunkSize       = "uplink-chunk-size",
	scMaxEachPostBytes    = "sc-max-each-post-bytes",
	scMinPostsIntervalMs  = "sc-min-posts-interval-ms",
}

-- xmux 内部 camel → kebab
local XMUX_FIELD_MAP = {
	maxConcurrency     = "max-concurrency",
	maxConnections     = "max-connections",
	cMaxReuseTimes     = "c-max-reuse-times",
	hMaxRequestTimes   = "h-max-request-times",
	hMaxReusableSecs   = "h-max-reusable-secs",
	hKeepAlivePeriod   = "h-keep-alive-period",
}

local function convert_xhttp_pair(key, value)
	-- xmux → reuse-settings
	if key == "xmux" and type(value) == "table" then
		local out = {}
		for k, v in pairs(value) do
			local mapped = XMUX_FIELD_MAP[k]
			if mapped then
				out[mapped] = v
			end
		end
		if next(out) == nil then return nil, nil end
		return "reuse-settings", out
	end

	-- downloadSettings → download-settings（只保留 xhttp 部分）
	if key == "downloadSettings" and type(value) == "table" then
		local out = {}
		for k, v in pairs(value) do
			if k == "xmux" then
				local nk, nv = convert_xhttp_pair(k, v)
				if nk then out[nk] = nv end
			elseif k == "path" or k == "host" then
				out[k] = v
			elseif XHTTP_FIELD_MAP[k] then
				if not (k == "headers" and type(v) == "table" and next(v) == nil) then
					out[XHTTP_FIELD_MAP[k]] = v
				end
			end
		end
		if next(out) == nil then return nil, nil end
		return "download-settings", out
	end

	if key == "headers" and type(value) == "table" then
		if next(value) == nil then
			return nil, nil
		end
		return "headers", value
	end

	local mapped = XHTTP_FIELD_MAP[key]
	if mapped then
		return mapped, value
	end

	return nil, nil
end

local function apply_xhttp_extra(opts, sid)
	if get_server_field(sid, "enable_xhttp_extra", "0") ~= "1" then
		return
	end
	local raw = get_server_field(sid, "xhttp_extra", "")
	if raw == "" or not ok_jsonc or not jsonc then
		return
	end

	local decoded = nixio.bin.b64decode(raw)
	if not decoded then
		return
	end

	local extra = jsonc.parse(decoded)
	if type(extra) ~= "table" then
		return
	end

	for k, v in pairs(extra) do
		local new_key, new_val = convert_xhttp_pair(k, v)
		if new_key then
			opts[new_key] = new_val
		end
	end
end

local function apply_v2ray_transport_options(proxy, sid)
	local transport = get_server_field(sid, "transport", "raw")
	if transport == "raw" or transport == "tcp" or transport == "" then
		return
	end

	if transport == "ws" then
		proxy.network = "ws"
		proxy["ws-opts"] = {
			path = string_or_nil(get_server_field(sid, "ws_path", "")),
			headers = first_nonempty(get_server_field(sid, "ws_host", ""), get_server_field(sid, "tls_host", "")) and {
				Host = first_nonempty(get_server_field(sid, "ws_host", ""), get_server_field(sid, "tls_host", ""))
			} or nil
		}
	elseif transport == "httpupgrade" then
		proxy.network = "ws"
		proxy["ws-opts"] = {
			path = string_or_nil(get_server_field(sid, "httpupgrade_path", "")),
			headers = first_nonempty(get_server_field(sid, "httpupgrade_host", ""), get_server_field(sid, "tls_host", "")) and {
				Host = first_nonempty(get_server_field(sid, "httpupgrade_host", ""), get_server_field(sid, "tls_host", ""))
			} or nil,
			["v2ray-http-upgrade"] = true
		}
	elseif transport == "h2" then
		local host = first_nonempty(get_server_field(sid, "h2_host", ""), get_server_field(sid, "tls_host", ""))
		proxy.network = "h2"
		proxy["h2-opts"] = {
			host = host and split_alpn(host) or nil,
			path = string_or_nil(get_server_field(sid, "h2_path", ""))
		}
	elseif transport == "grpc" then
		proxy.network = "grpc"
		proxy["grpc-opts"] = {
			["grpc-service-name"] = string_or_nil(get_server_field(sid, "serviceName", ""))
		}
	elseif transport == "xhttp" and proxy.type == "vless" then
		proxy.network = "xhttp"
		proxy["xhttp-opts"] = {
			path = string_or_nil(get_server_field(sid, "xhttp_path", "")),
			host = string_or_nil(get_server_field(sid, "xhttp_host", "")),
			mode = string_or_nil(get_server_field(sid, "xhttp_mode", ""))
		}
		apply_xhttp_extra(proxy["xhttp-opts"], sid)
	end
end

local function can_mihomo_handle_v2ray_transport(protocol, sid)
	local transport = get_server_field(sid, "transport", "raw")
	if transport == "" or transport == "raw" or transport == "tcp" then
		if get_server_field(sid, "tcp_guise", "none") == "http" then
			return false
		end
		return true
	end
	if protocol == "socks" or protocol == "http" then
		return false
	end
	if transport == "ws" or transport == "httpupgrade" or transport == "h2" or transport == "grpc" then
		return true
	end
	return protocol == "vless" and transport == "xhttp"
end

local function build_v2ray_mihomo_proxy(sid)
	local node_type = get_server_field(sid, "type", "")
	local protocol = get_server_field(sid, "v2ray_protocol", "vmess")
	local proxy = {
		name = sid,
		server = get_server_field(sid, "server", ""),
		port = tonumber(get_server_field(sid, "server_port", "0")) or 0,
		udp = true,
		tfo = bool_enabled(get_server_field(sid, "fast_open", "0"))
	}

	if node_type == "socks5" then
		proxy.type = "socks5"
		if get_server_field(sid, "auth_enable", "0") == "1" then
			proxy.username = string_or_nil(get_server_field(sid, "username", ""))
			proxy.password = string_or_nil(get_server_field(sid, "password", ""))
		end
	elseif protocol == "vmess" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "vmess"
		proxy.uuid = first_nonempty(get_server_field(sid, "vmess_id", ""), get_server_field(sid, "vmess_uuid", "")) or ""
		proxy.alterId = tonumber(get_server_field(sid, "alter_id", "0")) or 0
		proxy.cipher = first_nonempty(get_server_field(sid, "security", ""), get_server_field(sid, "vmess_method", ""), "auto")
		apply_v2ray_tls_options(proxy, sid)
		apply_v2ray_transport_options(proxy, sid)
	elseif protocol == "vless" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "vless"
		proxy.uuid = get_server_field(sid, "vmess_id", "")
		proxy.flow = string_or_nil(get_server_field(sid, "tls_flow", ""))
		proxy.encryption = get_server_field(sid, "vless_encryption", "")
		apply_v2ray_tls_options(proxy, sid)
		apply_v2ray_transport_options(proxy, sid)
	elseif protocol == "trojan" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "trojan"
		proxy.password = get_server_field(sid, "password", "")
		apply_trojan_tls_options(proxy, sid)
		apply_v2ray_transport_options(proxy, sid)
	elseif protocol == "shadowsocks" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "ss"
		proxy.cipher = get_server_field(sid, "encrypt_method_ss", "none")
		proxy.password = get_server_field(sid, "password", "")
		build_shadowsocks_plugin(proxy, sid)
	elseif protocol == "anytls" then
		proxy.type = "anytls"
		proxy.password = get_server_field(sid, "password", "")
		apply_trojan_tls_options(proxy, sid)
		proxy["idle-session-check-interval"] = number_or_nil(get_server_field(sid, "anytls_idle_session_check_interval", ""))
		proxy["idle-session-timeout"] = number_or_nil(get_server_field(sid, "anytls_idle_session_timeout", ""))
		proxy["min-idle-session"] = number_or_nil(get_server_field(sid, "anytls_min_idle_session", ""))
	elseif protocol == "hysteria2" then
		proxy.type = "hysteria2"
		proxy.password = get_server_field(sid, "hy2_auth", "")
		proxy.ports = string_or_nil(get_server_field(sid, "port_range", ""))
		proxy.up = string_or_nil(get_server_field(sid, "uplink_capacity", "")) and (get_server_field(sid, "uplink_capacity", "") .. " Mbps") or nil
		proxy.down = string_or_nil(get_server_field(sid, "downlink_capacity", "")) and (get_server_field(sid, "downlink_capacity", "") .. " Mbps") or nil
		proxy.sni = string_or_nil(get_server_field(sid, "tls_host", ""))
		proxy.fingerprint = string_or_nil(get_server_field(sid, "tls_CertSha", ""))
		proxy["skip-cert-verify"] = bool_enabled(get_server_field(sid, "insecure", "0"))
		local alpn = split_alpn(get_server_field(sid, "tls_alpn", ""))
		if #alpn > 0 then
			proxy.alpn = alpn
		end
		if get_server_field(sid, "flag_obfs", "0") == "1" then
			local obfs_type = get_server_field(sid, "obfs_type", "")
			proxy.obfs = string_or_nil(obfs_type)
			proxy["obfs-password"] = string_or_nil(get_server_field(sid, "salamander", ""))
			if obfs_type == "gecko" then
				local min = tonumber(get_server_field(sid, "obfs_MinPacketSize", "")) or 512
				local max = tonumber(get_server_field(sid, "obfs_MaxPacketSize", "")) or 1200
				if min <= 0 or min > max or max > 2048 then
					min = 512
					max = 1200
				end
				proxy["obfs-min-packet-size"] = min
				proxy["obfs-max-packet-size"] = max
			end
		end
	elseif protocol == "socks" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "socks5"
		if get_server_field(sid, "socks_ver", "5") ~= "5" then
			return nil
		end
		if get_server_field(sid, "auth_enable", "0") == "1" then
			proxy.username = string_or_nil(get_server_field(sid, "username", ""))
			proxy.password = string_or_nil(get_server_field(sid, "password", ""))
		end
		apply_v2ray_tls_options(proxy, sid)
	elseif protocol == "http" then
		if not can_mihomo_handle_v2ray_transport(protocol, sid) then
			return nil
		end
		proxy.type = "http"
		if get_server_field(sid, "auth_enable", "0") == "1" then
			proxy.username = string_or_nil(get_server_field(sid, "username", ""))
			proxy.password = string_or_nil(get_server_field(sid, "password", ""))
		end
		apply_v2ray_tls_options(proxy, sid)
	elseif protocol == "wireguard" then
		local ip, ipv6 = split_wireguard_addresses(get_server_field(sid, "local_addresses", ""))
		proxy.type = "wireguard"
		proxy["private-key"] = get_server_field(sid, "private_key", "")
		proxy["public-key"] = get_server_field(sid, "peer_pubkey", "")
		proxy["pre-shared-key"] = string_or_nil(get_server_field(sid, "preshared_key", ""))
		proxy.ip = ip
		proxy.ipv6 = ipv6
		proxy["allowed-ips"] = split_local_addresses(get_server_field(sid, "allowedips", "0.0.0.0/0"))
		proxy.reserved = parse_wireguard_reserved(sid)
		proxy["persistent-keepalive"] = number_or_nil(get_server_field(sid, "keepaliveperiod", ""))
		proxy.mtu = number_or_nil(get_server_field(sid, "mtu", ""))
	elseif protocol == "snell" then
		proxy.type = "snell"
		proxy.psk = get_server_field(sid, "snell_psk", "")
		proxy.version = tonumber(get_server_field(sid, "snell_version", "4")) or 4
		proxy.reuse = get_server_field(sid, "snell_reuse", "0") == "1"
		proxy.udp = proxy.version >= 3
		local obfs_mode = string_or_nil(get_server_field(sid, "snell_obfs", ""))
		local obfs_host = string_or_nil(get_server_field(sid, "snell_obfs_host", ""))
		if obfs_mode or obfs_host then
			proxy["obfs-opts"] = {
				mode = obfs_mode,
				host = obfs_host
			}
		end
	else
		return nil
	end

	if not proxy.server or proxy.server == "" or not proxy.port or proxy.port == 0 then
		return nil
	end
	if proxy.type == "snell" and (not proxy.psk or proxy.psk == "") then
		return nil
	end
	return proxy
end

local function build_single_proxy_runtime_doc(proxy, local_port, socks_port, mode)
	local dns_mode = uci:get_first("shadowsocksr", "global", "pdnsd_enable", "0")
	local listen_port = tonumber(local_port)
	local socks_listen = tonumber(socks_port)
	local doc = {
		["allow-lan"] = true,
		["bind-address"] = ipv6_enabled() and "*" or "0.0.0.0",
		ipv6 = ipv6_enabled(),
		mode = "rule",
		["log-level"] = "silent",
		["find-process-mode"] = "off",
		["unified-delay"] = true,
		["tcp-concurrent"] = true,
		["routing-mark"] = 255,
		proxies = { proxy },
		["proxy-groups"] = {
			{
				name = "PROXY",
				type = "select",
				proxies = { proxy.name }
			}
		},
		rules = { "MATCH,PROXY" },
		tun = { enable = false },
		profile = { ["store-selected"] = true },
		dns = {
			enable = dns_mode == "7",
			["enhanced-mode"] = "redir-host",
			listen = "127.0.0.1:5335",
			ipv6 = get_filter_aaaa() ~= "1"
		}
	}

	if mode == "socks" then
		doc["socks-port"] = listen_port
	else
		doc["redir-port"] = listen_port
		doc["tproxy-port"] = listen_port
		if socks_listen and socks_listen > 0 then
			doc["socks-port"] = socks_listen
		end
	end
	if doc["socks-port"] and doc["socks-port"] > 0 then
		local socks5_auth = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_auth", "noauth")
		if socks5_auth == "password" then
			local socks5_user = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_user", "")
			local socks5_pass = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_pass", "")

			if socks5_user == "" or socks5_pass == "" then
				io.stderr:write("警告：SOCKS5 代理未完整配置用户名或密码，已自动降级为无认证模式 (noauth)！\n")
			else
				doc["authentication"] = {
					string.format("%s:%s", socks5_user, socks5_pass)
				}
			end
		end
	end


	return doc
end

local function pick_plugin_opt(plugin_opts, ...)
	for i = 1, select("#", ...) do
		local key = select(i, ...)
		local value = plugin_opts[key]
		if value ~= nil and value ~= "" then
			return value
		end
	end
	return nil
end

local function parse_plugin_headers(plugin_opts)
	local headers = {}
	local raw_headers = pick_plugin_opt(plugin_opts, "headers", "header")

	if raw_headers and ok_jsonc and jsonc then
		local decoded = jsonc.parse(raw_headers)
		if type(decoded) == "table" then
			for key, value in pairs(decoded) do
				headers[tostring(key)] = tostring(value)
			end
		end
	end

	if raw_headers and next(headers) == nil then
		for part in tostring(raw_headers):gmatch("[^|,]+") do
			local key, value = part:match("^%s*([^=:]+)%s*[:=]%s*(.-)%s*$")
			if key and key ~= "" and value and value ~= "" then
				headers[key] = value
			end
		end
	end

	for key, value in pairs(plugin_opts) do
		local header_name = key:match("^headers[%.:](.+)$")
			or key:match("^header[%.:](.+)$")
			or key:match("^header_(.+)$")
		if header_name and header_name ~= "" and value ~= "" then
			headers[header_name] = value
		end
	end

	return next(headers) and headers or nil
end

local function get_plugin_client_fingerprint(sid, plugin_opts)
	return string_or_nil(
		pick_plugin_opt(
			plugin_opts,
			"client-fingerprint",
			"client_fingerprint",
			"fingerprint"
		) or get_server_field(sid, "fingerprint", "")
	)
end

local function normalize_plugin_name(plugin)
	local value = tostring(plugin or ""):lower()
	if value == "" or value == "none" then
		return ""
	end
	if value == "simple-obfs" then
		return "obfs-local"
	end
	if value == "obfs" then
		return "obfs-local"
	end
	if value == "shadowtls" then
		return "shadow-tls"
	end
	if value == "gost" then
		return "gost-plugin"
	end
	if value == "kcp-tun" then
		return "kcptun"
	end
	return value
end

function build_shadowsocks_plugin(proxy, sid)
	local plugin = normalize_plugin_name(get_server_field(sid, "plugin", ""))
	local plugin_opts = parse_plugin_opts(get_server_field(sid, "plugin_opts", ""))

	if plugin == "" then
		return
	end

	if plugin == "obfs-local" then
		proxy.plugin = "obfs"
		proxy["plugin-opts"] = {
			mode = pick_plugin_opt(plugin_opts, "obfs", "mode") or "http",
			host = string_or_nil(pick_plugin_opt(plugin_opts, "obfs-host", "obfs_host", "host"))
		}
		return
	end

	if plugin == "v2ray-plugin" or plugin == "xray-plugin" then
		proxy.plugin = "v2ray-plugin"
		proxy["plugin-opts"] = {
			mode = pick_plugin_opt(plugin_opts, "mode") or "websocket",
			tls = bool_default(pick_plugin_opt(plugin_opts, "tls"), false),
			fingerprint = string_or_nil(pick_plugin_opt(plugin_opts, "fingerprint")),
			["skip-cert-verify"] = bool_default(pick_plugin_opt(plugin_opts, "skip-cert-verify", "skip_cert_verify", "insecure"), false),
			host = string_or_nil(pick_plugin_opt(plugin_opts, "host")),
			path = string_or_nil(pick_plugin_opt(plugin_opts, "path")),
			mux = bool_default(pick_plugin_opt(plugin_opts, "mux"), false),
			headers = parse_plugin_headers(plugin_opts),
			["v2ray-http-upgrade"] = bool_default(pick_plugin_opt(plugin_opts, "v2ray-http-upgrade", "v2ray_http_upgrade"), false)
		}
		return
	end

	if plugin == "gost-plugin" then
		proxy.plugin = "gost-plugin"
		proxy["plugin-opts"] = {
			mode = pick_plugin_opt(plugin_opts, "mode") or "websocket",
			tls = bool_default(pick_plugin_opt(plugin_opts, "tls"), false),
			fingerprint = string_or_nil(pick_plugin_opt(plugin_opts, "fingerprint")),
			["skip-cert-verify"] = bool_default(pick_plugin_opt(plugin_opts, "skip-cert-verify", "skip_cert_verify", "insecure"), false),
			host = string_or_nil(pick_plugin_opt(plugin_opts, "host")),
			path = string_or_nil(pick_plugin_opt(plugin_opts, "path")),
			mux = bool_default(pick_plugin_opt(plugin_opts, "mux"), false),
			headers = parse_plugin_headers(plugin_opts)
		}
		return
	end

	if plugin == "shadow-tls" then
		local host, port = split_host_port(pick_plugin_opt(plugin_opts, "host") or "")
		local version
		if plugin_opts.v3 == "1" or plugin_opts.version == "3" then
			version = 3
		elseif plugin_opts.v2 == "1" or plugin_opts.version == "2" then
			version = 2
		elseif plugin_opts.v1 == "1" or plugin_opts.version == "1" then
			version = 1
		end
		proxy.plugin = "shadow-tls"
		proxy["client-fingerprint"] = get_plugin_client_fingerprint(sid, plugin_opts)
		proxy["plugin-opts"] = {
			host = host ~= "" and host or nil,
			port = number_or_nil(port),
			password = string_or_nil(pick_plugin_opt(plugin_opts, "passwd", "password")),
			version = version
		}
		return
	end

	if plugin == "restls" then
		proxy.plugin = "restls"
		proxy["client-fingerprint"] = get_plugin_client_fingerprint(sid, plugin_opts)
		proxy["plugin-opts"] = {
			host = string_or_nil(pick_plugin_opt(plugin_opts, "host")),
			password = string_or_nil(pick_plugin_opt(plugin_opts, "passwd", "password")),
			["version-hint"] = string_or_nil(pick_plugin_opt(plugin_opts, "version-hint", "version_hint")),
			["restls-script"] = string_or_nil(pick_plugin_opt(plugin_opts, "restls-script", "restls_script"))
		}
		return
	end

	if plugin == "kcptun" then
		proxy.plugin = "kcptun"
		proxy["plugin-opts"] = {
			key = string_or_nil(pick_plugin_opt(plugin_opts, "key", "passwd", "password")),
			crypt = string_or_nil(pick_plugin_opt(plugin_opts, "crypt")),
			mode = string_or_nil(pick_plugin_opt(plugin_opts, "mode")),
			conn = number_or_nil(pick_plugin_opt(plugin_opts, "conn")),
			autoexpire = number_or_nil(pick_plugin_opt(plugin_opts, "autoexpire")),
			scavengettl = number_or_nil(pick_plugin_opt(plugin_opts, "scavengettl")),
			mtu = number_or_nil(pick_plugin_opt(plugin_opts, "mtu")),
			ratelimit = number_or_nil(pick_plugin_opt(plugin_opts, "ratelimit")),
			sndwnd = number_or_nil(pick_plugin_opt(plugin_opts, "sndwnd")),
			rcvwnd = number_or_nil(pick_plugin_opt(plugin_opts, "rcvwnd")),
			datashard = number_or_nil(pick_plugin_opt(plugin_opts, "datashard")),
			parityshard = number_or_nil(pick_plugin_opt(plugin_opts, "parityshard")),
			dscp = number_or_nil(pick_plugin_opt(plugin_opts, "dscp")),
			nocomp = bool_default(pick_plugin_opt(plugin_opts, "nocomp"), false),
			acknodelay = bool_default(pick_plugin_opt(plugin_opts, "acknodelay"), false),
			nodelay = number_or_nil(pick_plugin_opt(plugin_opts, "nodelay")),
			interval = number_or_nil(pick_plugin_opt(plugin_opts, "interval")),
			resend = number_or_nil(pick_plugin_opt(plugin_opts, "resend")),
			sockbuf = number_or_nil(pick_plugin_opt(plugin_opts, "sockbuf")),
			smuxver = number_or_nil(pick_plugin_opt(plugin_opts, "smuxver")),
			smuxbuf = number_or_nil(pick_plugin_opt(plugin_opts, "smuxbuf")),
			framesize = number_or_nil(pick_plugin_opt(plugin_opts, "framesize")),
			streambuf = number_or_nil(pick_plugin_opt(plugin_opts, "streambuf")),
			keepalive = number_or_nil(pick_plugin_opt(plugin_opts, "keepalive"))
		}
		return
	end

	proxy.plugin = plugin
	if next(plugin_opts) then
		proxy["plugin-opts"] = plugin_opts
	end
end

local function build_kcptun_plugin(proxy, sid)
	if not bool_enabled(get_server_field(sid, "kcp_enable", "0")) then
		return
	end

	proxy.plugin = "kcptun"
	proxy.port = tonumber(get_server_field(sid, "kcp_port", "0")) or proxy.port
	proxy["plugin-opts"] = {
		key = get_server_field(sid, "kcp_password", ""),
		mode = "fast",
		mtu = 1350
	}
end

local function build_shadowsocks_runtime_doc(sid, local_port, socks_port, mode)
	local dns_mode = uci:get_first("shadowsocksr", "global", "pdnsd_enable", "0")
	local server = get_server_field(sid, "server", "")
	local server_port = tonumber(get_server_field(sid, "server_port", "0")) or 0
	local method = get_server_field(sid, "encrypt_method_ss", "none")
	local password = get_server_field(sid, "password", "")
	local proxy = {
		name = sid,
		type = "ss",
		server = server,
		port = server_port,
		cipher = method,
		password = password,
		udp = true,
		tfo = bool_enabled(get_server_field(sid, "fast_open", "0"))
	}

	if get_server_field(sid, "type", "") == "ss" then
		build_kcptun_plugin(proxy, sid)
	end
	if proxy.plugin == nil then
		build_shadowsocks_plugin(proxy, sid)
	end

	local doc = {
		["allow-lan"] = true,
		["bind-address"] = ipv6_enabled() and "*" or "0.0.0.0",
		ipv6 = ipv6_enabled(),
		mode = "rule",
		["log-level"] = "silent",
		["find-process-mode"] = "off",
		["unified-delay"] = true,
		["tcp-concurrent"] = true,
		["routing-mark"] = 255,
		proxies = { proxy },
		["proxy-groups"] = {
			{
				name = "PROXY",
				type = "select",
				proxies = { sid }
			}
		},
		rules = { "MATCH,PROXY" },
		tun = { enable = false },
		profile = { ["store-selected"] = true },
		dns = {
			enable = dns_mode == "7",
			["enhanced-mode"] = "redir-host",
			listen = "127.0.0.1:5335",
			ipv6 = get_filter_aaaa() ~= "1"
		}
	}

	local listen_port = tonumber(local_port)
	local socks_listen = tonumber(socks_port)
	if mode == "socks" then
		doc["socks-port"] = listen_port
	else
		doc["redir-port"] = listen_port
		doc["tproxy-port"] = listen_port
		if socks_listen and socks_listen > 0 then
			doc["socks-port"] = socks_listen
		end
	end

	if doc["socks-port"] and doc["socks-port"] > 0 then
		local socks5_auth = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_auth", "noauth")
		if socks5_auth == "password" then
			local socks5_user = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_user", "")
			local socks5_pass = uci:get_first("shadowsocksr", "socks5_proxy", "socks5_pass", "")

			if socks5_user == "" or socks5_pass == "" then
				io.stderr:write("警告：SOCKS5 代理未完整配置用户名或密码，已自动降级为无认证模式 (noauth)！\n")
			else
				doc["authentication"] = {
					string.format("%s:%s", socks5_user, socks5_pass)
				}
			end
		end
	end


	return doc
end

local function generate_shadowsocks_runtime(sid, output_path, local_port, socks_port, mode)
	local doc = build_shadowsocks_runtime_doc(sid, local_port, socks_port, mode)
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end
	write_file(output_path, rendered)
	return true
end

local function generate_v2ray_runtime(sid, output_path, local_port, socks_port, mode)
	local proxy = build_v2ray_mihomo_proxy(sid)
	if not proxy then
		io.stderr:write("unsupported_or_invalid_v2ray_node\n")
		return false
	end
	local doc = build_single_proxy_runtime_doc(proxy, local_port, socks_port, mode)
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end
	write_file(output_path, rendered)
	return true
end

local function build_shadowsocks_server_doc(sid)
	local server_port = tonumber(get_server_field(sid, "server_port", "0")) or 0
	local method = get_server_field(sid, "encrypt_method_ss", "aes-128-gcm")
	local password = get_server_field(sid, "password", "")
	local listener = {
		name = sid,
		type = "shadowsocks",
		listen = "::",
		port = server_port,
		cipher = method,
		password = password,
		udp = true,
		tfo = bool_enabled(get_server_field(sid, "fast_open", "0"))
	}

	local plugin = normalize_plugin_name(get_server_field(sid, "plugin", ""))
	if plugin == "obfs-local" then
		local plugin_opts = parse_plugin_opts(get_server_field(sid, "plugin_opts", ""))
		listener.obfs = plugin_opts.obfs or plugin_opts.mode or "http"
		listener.obfs_opts = {
			mode = plugin_opts.obfs or plugin_opts.mode or "http",
			host = plugin_opts["obfs-host"] or plugin_opts.obfs_host or plugin_opts.host or nil
		}
	end

	return {
		["allow-lan"] = true,
		["bind-address"] = "*",
		["log-level"] = "silent",
		["find-process-mode"] = "off",
		listeners = { listener }
	}
end

local function generate_shadowsocks_server(sid, output_path)
	local doc = build_shadowsocks_server_doc(sid)
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end
	write_file(output_path, rendered)
	return true
end

local function build_mihomo_listener_doc(sid)
	local ltype = get_server_field(sid, "type", "")
	local server_port = tonumber(get_server_field(sid, "server_port", "0")) or 0
	local listener = {
		name = sid,
		type = ltype,
		listen = "::",
		port = server_port
	}

	if ltype == "vmess" then
		listener.users = {
			{
				username = "1",
				uuid = get_server_field(sid, "uuid", ""),
				alterId = tonumber(get_server_field(sid, "alter_id", "0")) or 0
			}
		}
	elseif ltype == "vless" then
		listener.users = {
			{
				username = "1",
				uuid = get_server_field(sid, "uuid", ""),
				flow = string_or_nil(get_server_field(sid, "flow", ""))
			}
		}
	elseif ltype == "trojan" then
		listener.users = {
			{
				username = "1",
				password = get_server_field(sid, "trojan_password", "")
			}
		}
	elseif ltype == "shadowsocks" then
		listener.type = "shadowsocks"
		listener.cipher = get_server_field(sid, "security", "chacha20-ietf-poly1305")
		listener.password = get_server_field(sid, "ss_password", "")
		listener.udp = true
	else
		return nil
	end

	local network = get_server_field(sid, "network", "tcp")
	if network == "ws" then
		listener["ws-path"] = string_or_nil(get_server_field(sid, "ws_path", "/"))
	elseif network == "grpc" then
		listener["grpc-service-name"] = string_or_nil(get_server_field(sid, "grpc_service", ""))
	end

	local cert = get_server_field(sid, "certpath", "")
	local key = get_server_field(sid, "keypath", "")
	if cert ~= "" and key ~= "" then
		listener.certificate = cert
		listener["private-key"] = key
	end

	return {
		["allow-lan"] = true,
		["bind-address"] = "*",
		["log-level"] = "silent",
		["find-process-mode"] = "off",
		listeners = { listener }
	}
end

local function generate_mihomo_listener(sid, output_path)
	local doc = build_mihomo_listener_doc(sid)
	if not doc then
		io.stderr:write("unsupported_listener\n")
		return false
	end
	local ok, rendered = pcall(lyaml.dump, { doc })
	if not ok or not rendered then
		io.stderr:write("dump_failed\n")
		return false
	end
	write_file(output_path, rendered)
	return true
end

local action = arg[1]
if action == "validate" then
	os.exit(validate(arg[2]) and 0 or 1)
elseif action == "filter" then
	os.exit(filter(arg[2], arg[3]) and 0 or 1)
elseif action == "prepare" then
	os.exit(prepare(arg[2], arg[3]) and 0 or 1)
elseif action == "merge" then
	os.exit(merge(arg[2], arg[3], arg[4]) and 0 or 1)
elseif action == "append_client_policy_rules" then
	os.exit(append_client_policy_rules(arg[2], arg[3]) and 0 or 1)
elseif action == "tuic" then
	os.exit(generate_tuic_runtime(arg[2], arg[3], arg[4], arg[5], arg[6]) and 0 or 1)
elseif action == "ss" then
	os.exit(generate_shadowsocks_runtime(arg[2], arg[3], arg[4], arg[5], arg[6]) and 0 or 1)
elseif action == "v2ray" then
	os.exit(generate_v2ray_runtime(arg[2], arg[3], arg[4], arg[5], arg[6]) and 0 or 1)
elseif action == "ss_server" then
	os.exit(generate_shadowsocks_server(arg[2], arg[3]) and 0 or 1)
elseif action == "v2ray_server" then
	os.exit(generate_mihomo_listener(arg[2], arg[3]) and 0 or 1)
else
	io.stderr:write("usage: clash_yaml.lua validate <yaml> | filter <yaml> <words> | prepare <input> <output> | merge <raw> <overlay> <output> | append_client_policy_rules <runtime_yaml> <sid> | tuic <sid> <output> <local_port> [socks_port] [mode] | ss <sid> <output> <local_port> [socks_port] [mode] | v2ray <sid> <output> <local_port> [socks_port] [mode] | ss_server <sid> <output> | v2ray_server <sid> <output>\n")
	os.exit(1)
end

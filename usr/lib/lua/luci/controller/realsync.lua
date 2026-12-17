-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 luci-app-realsync aidawangzero

module("luci.controller.realsync", package.seeall)

local nfs  = require "nixio.fs"
local sys  = require "luci.sys"
local http = require "luci.http"
local uci  = require "luci.model.uci"

local LOG_DIR  = "/var/log/realsync/"
local KEEP_DIR = "/etc/realsync/"

function index()
	if not nfs.access("/etc/config/realsync") then
		return
	end

	local root = entry({"admin", "services", "realsync"}, firstchild(), _("realsync 数据同步"), 50)
	root.dependent = true
	root.acl_depends = { "luci-app-realsync" }

	entry({"admin", "services", "realsync", "config"}, cbi("realsync/config"), _("配置信息"), 10).leaf = true
	entry({"admin", "services", "realsync", "status"}, template("realsync/status"), _("状态信息"), 20).leaf = true

	entry({"admin", "services", "realsync", "api", "tasks"},   call("api_tasks")).leaf = true
	entry({"admin", "services", "realsync", "api", "log"},     call("api_log")).leaf = true
	entry({"admin", "services", "realsync", "api", "clear"},   call("api_clear")).leaf = true
	entry({"admin", "services", "realsync", "api", "restart"}, call("api_restart")).leaf = true
end

-- ---------------------------------------------------------------- helpers

local function reply(tbl)
	http.prepare_content("application/json")
	http.write_json(tbl)
end

-- task names are UCI section names; refuse anything that could leave LOG_DIR
local function valid_name(s)
	return type(s) == "string" and s:match("^[%w_]+$") ~= nil
end

-- { section = true/false } for every instance procd knows about
local function procd_instances()
	local seen = {}
	local raw = sys.exec("ubus call service list '{\"name\":\"realsync\"}' 2>/dev/null") or ""
	local ok, jsonc = pcall(require, "luci.jsonc")
	if ok and raw ~= "" then
		local doc = jsonc.parse(raw)
		local inst = doc and doc.realsync and doc.realsync.instances
		if type(inst) == "table" then
			for name, info in pairs(inst) do
				seen[name] = (type(info) == "table" and info.running == true)
			end
		end
	end
	return seen
end

local function stamp_text(name)
	local n = tonumber(nfs.readfile(KEEP_DIR .. name .. ".last") or "")
	if n and n > 0 then
		return os.date("%Y-%m-%d %H:%M:%S", n)
	end
	return ""
end

local function file_size(path)
	local st = nfs.stat(path)
	return st and st.size or 0
end

-- ------------------------------------------------------------------- API

function api_tasks()
	local running = procd_instances()
	local out = {}

	uci.cursor():foreach("realsync", "task", function(s)
		local name = s[".name"]
		local on = (s.enabled == "1")
		local mode = (s.mode == "hot") and "hot" or "cold"
		local state = "未启用"
		if on then
			state = running[name] and "运行中" or "未启动"
		end
		out[#out + 1] = {
			name      = name,
			enabled   = on,
			mode      = mode,
			state     = state,
			source    = s.source_dir or "",
			dest      = s.dest_dir or "",
			container = (mode == "cold") and (s.docker_container or "") or "",
			last_ok   = (mode == "cold") and stamp_text(name) or "",
			log_bytes = file_size(LOG_DIR .. name .. ".log")
		}
	end)

	local up = false
	for _, v in pairs(running) do
		if v then up = true end
	end
	reply({ service = up and "运行中" or "未启动", tasks = out })
end

function api_log()
	local name  = http.formvalue("task")
	local lines = tonumber(http.formvalue("lines")) or 200
	lines = math.max(1, math.min(2000, math.floor(lines)))

	if not valid_name(name) then
		return reply({ error = "非法的任务名称" })
	end

	local path = LOG_DIR .. name .. ".log"
	if not nfs.access(path) then
		return reply({ task = name, log = "" })
	end
	reply({ task = name, log = sys.exec("tail -n " .. lines .. " '" .. path .. "' 2>/dev/null") })
end

-- empty a file in place; judge the result by looking at the file, not at the
-- return value of a write helper (those differ between LuCI versions)
local function empty_file(path)
	if not nfs.access(path) then
		return true
	end
	local fh = io.open(path, "w")
	if not fh then
		return false
	end
	fh:close()
	return file_size(path) == 0
end

function api_clear()
	local name = http.formvalue("task")
	if not valid_name(name) then
		return reply({ ok = false, message = "非法的任务名称" })
	end
	local path = LOG_DIR .. name .. ".log"
	local ok = empty_file(path)
	nfs.remove(path .. ".1")
	reply({ ok = ok, message = ok and "日志已清空" or "清空日志失败" })
end

function api_restart()
	local rc = sys.call("/etc/init.d/realsync restart >/dev/null 2>&1")
	-- rc alone is not trustworthy for init scripts: also accept "something is running"
	local ok = (rc == 0)
	if not ok then
		for _, up in pairs(procd_instances()) do
			if up then ok = true end
		end
	end
	reply({ ok = ok, message = ok and "服务已重启" or "服务重启失败" })
end

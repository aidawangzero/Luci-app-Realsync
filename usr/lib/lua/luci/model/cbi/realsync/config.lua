-- SPDX-License-Identifier: GPL-3.0-or-later
-- Copyright (C) 2026 luci-app-realsync aidawangzero

local fs  = require "nixio.fs"
local sys = require "luci.sys"

local function trim(s)
	return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function dir_rule(label)
	return function(self, value)
		local p = trim(value)
		if p == "" then
			return nil, label .. "不能为空"
		end
		if fs.stat(p, "type") ~= "dir" then
			return nil, label .. "不存在或不是目录: " .. p
		end
		return p
	end
end

local m, s

m = Map("realsync", "realsync 配置管理",
	"管理两类同步任务：热备（按固定周期持续同步，不影响任何服务）和冷备（仅在夜间窗口执行，先停止 Docker 容器再同步，完成后自动启动）")

-- small builders so every option is declared as one line of data
local function choice(sec, key, label, items, default)
	local o = sec:option(ListValue, key, label)
	for _, it in ipairs(items) do
		o:value(it[1], it[2])
	end
	o.default = default
	return o
end

local function number(sec, key, label, range, default)
	local o = sec:option(Value, key, label)
	o.datatype = range
	o.default = default
	o.placeholder = default
	return o
end

local function flag(sec, key, label)
	local o = sec:option(Flag, key, label)
	o.default = 0
	return o
end

-- ------------------------------------------------------------- global
s = m:section(TypedSection, "globals", "全局设置")
s.anonymous = true
s.addremove = false

choice(s, "log_level", "日志级别",
	{ { "debug", "调试" }, { "info", "信息" }, { "warn", "警告" }, { "error", "错误" } }, "info")
number(s, "max_log_size_mb", "单个日志上限（MB）", "range(1,1024)", "10")
number(s, "window_start", "冷备窗口开始（时）", "range(0,23)", "0")
number(s, "window_end", "冷备窗口结束（时）", "range(0,23)", "8")

-- ------------------------------------------------------ help card
s = m:section(SimpleSection, "任务类型与新建说明")
s.template = "realsync/ui_hint"

-- -------------------------------------------------------------- tasks
s = m:section(TypedSection, "task", "同步任务")
s.anonymous = false
s.addremove = true
s.template = "cbi/tblsection"

local on = s:option(Flag, "enabled", "启用")
on.default = 1

choice(s, "mode", "模式",
	{ { "hot", "热备（持续同步）" }, { "cold", "冷备（夜间+停容器）" } }, "cold")

for _, d in ipairs({
	{ "source_dir", "源目录" },
	{ "dest_dir",   "目标目录" },
}) do
	local o = s:option(Value, d[1], d[2])
	o.rmempty = false
	o.validate = dir_rule(d[2])
end

local period = s:option(Value, "delay_seconds", "同步周期（秒）")
period.default = "604800"
function period.validate(self, value)
	local n = tonumber(trim(value))
	if not n or n < 1 or n ~= math.floor(n) then
		return nil, "周期必须为正整数（热备如 2、60；冷备如每天 82800、每周 604800）"
	end
	return tostring(math.floor(n))
end

local box = s:option(Value, "docker_container", "Docker 容器名（仅冷备）")
box.rmempty = true
box.placeholder = "留空为普通目录"
box:depends("mode", "cold")
function box.validate(self, value)
	local v = trim(value)
	if v ~= "" and not v:match("^[%w_.-]+$") then
		return nil, "容器名只能包含字母、数字、下划线、点或短横线"
	end
	return v
end

flag(s, "delete_files", "镜像删除目标多余文件")
flag(s, "allow_rootfs", "允许系统盘路径")

-- apply: restart the service a moment after the page has been answered
function m.on_after_commit(self)
	if fs.access("/etc/init.d/realsync") then
		sys.call("(sleep 2; /etc/init.d/realsync restart) >/dev/null 2>&1 &")
	end
end

return m

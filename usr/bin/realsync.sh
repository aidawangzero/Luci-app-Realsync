#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 luci-app-realsync aidawangzero
#
# realsync.sh - rsync based data sync for OpenWrt / iStoreOS.
#
#   hot   sync every <delay_seconds>, at any time, services are left alone
#   cold  back up every <delay_seconds> but only inside the night window; when a
#         docker container is configured it is stopped before the copy and
#         started again afterwards (default mode)
#
# usage: realsync.sh <task>         daemon loop (started by procd)
#        realsync.sh <task> once    one pass right now, ignoring interval/window

. /lib/functions.sh

TASK="$1"
RUN_ARG="$2"
if [ -z "$TASK" ]; then
    echo "usage: $0 <task> [once]" >&2
    exit 1
fi

LOG_DIR=/var/log/realsync            # tmpfs: logs, lock, scratch output
KEEP_DIR=/etc/realsync               # persistent: timestamps, pending-restore note
LOG_FILE=$LOG_DIR/$TASK.log
STAMP_FILE=$KEEP_DIR/$TASK.last
PENDING_FILE=$KEEP_DIR/$TASK.pending
OLD_STAMP_FILE=$LOG_DIR/$TASK.last
LOCK_PATH=$LOG_DIR/.lock_$TASK
OUT_FILE=$LOG_DIR/$TASK.rsync.out
POLL_SECS=600                        # cold mode: how often to look at the clock
RETRY_SECS=3600                      # cold mode: pause after a failed attempt

mkdir -p "$LOG_DIR" "$KEEP_DIR" 2>/dev/null

num_or() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }

# ---------------------------------------------------------------- settings
config_load realsync
cfg()  { config_get "$1" "$TASK" "$2" "$3"; }
gcfg() { config_get "$1" settings "$2" "$3"; }

gcfg LOG_LEVEL log_level info
gcfg WIN_FROM window_start 0
gcfg WIN_TO window_end 8
gcfg LOG_MB max_log_size_mb 10
cfg ENABLED enabled 0
cfg MODE mode cold
cfg SRC source_dir ""
cfg DST dest_dir ""
cfg PERIOD delay_seconds ""
cfg CONTAINER docker_container ""
cfg PRUNE delete_files 0
cfg STOP_WAIT stop_timeout 120
cfg ALLOW_ROOT allow_rootfs 0

WIN_FROM=$(num_or "$WIN_FROM" 0)
WIN_TO=$(num_or "$WIN_TO" 8)
STOP_WAIT=$(num_or "$STOP_WAIT" 120)
PERIOD=$(num_or "$PERIOD" 604800)
[ "$PERIOD" -ge 1 ] || PERIOD=604800
LOG_MB=$(num_or "$LOG_MB" 10)
[ "$LOG_MB" -ge 1 ] || LOG_MB=10
LOG_LIMIT=$((LOG_MB * 1048576))
case "$MODE" in hot|cold) ;; *) MODE=cold ;; esac

# ----------------------------------------------------------------- logging
lvl_num() {
    case "$1" in
        debug|DEBUG) echo 0 ;;
        warn|WARN) echo 2 ;;
        error|ERROR) echo 3 ;;
        *) echo 1 ;;                 # info, success, anything else
    esac
}
MIN_LVL=$(lvl_num "$LOG_LEVEL")

say() {
    local lv="$1" size
    shift
    [ "$(lvl_num "$lv")" -ge "$MIN_LVL" ] || return 0
    printf '[%s] [%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
        "$(echo "$lv" | tr 'a-z' 'A-Z')" "$TASK" "$*" >> "$LOG_FILE"
    size=$(num_or "$(wc -c < "$LOG_FILE" 2>/dev/null)" 0)
    if [ "$size" -ge "$LOG_LIMIT" ]; then
        mv -f "$LOG_FILE" "$LOG_FILE.1"
        printf '[%s] [INFO] [%s] 日志文件已轮转\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$TASK" > "$LOG_FILE"
    fi
}

# ------------------------------------------------------ run state & cleanup
HAVE_LOCK=0        # 1 while this process owns $LOCK_PATH
STOPPED=""         # container this process stopped and still owes a start
BG_PID=""          # background child we are currently waiting for

docker_up()    { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
docker_exists() { docker inspect "$1" >/dev/null 2>&1; }

bring_back() {
    [ -n "$STOPPED" ] || return 0
    local name="$STOPPED" tries=0
    while [ "$tries" -lt 3 ]; do
        if docker start "$name" >/dev/null 2>&1; then
            say INFO "已恢复启动 Docker 容器: $name"
            rm -f "$PENDING_FILE"
            STOPPED=""
            sleep 3
            docker_up "$name" || say WARN "容器 $name 启动后未处于运行状态，请检查"
            return 0
        fi
        tries=$((tries + 1))
        sleep 3
    done
    # keep the pending note: the next service start retries
    say ERROR "恢复启动 Docker 容器失败，请手动检查: $name"
    return 1
}

lock_owner_alive() {
    local owner
    owner=$(cat "$LOCK_PATH/pid" 2>/dev/null)
    [ -n "$owner" ] && kill -0 "$owner" 2>/dev/null
}

take_lock() {
    if ! mkdir "$LOCK_PATH" 2>/dev/null; then
        lock_owner_alive && return 1
        say WARN "发现陈旧的锁（持有进程已不存在），已清理"
        rm -rf "$LOCK_PATH"
        mkdir "$LOCK_PATH" 2>/dev/null || return 1
    fi
    echo $$ > "$LOCK_PATH/pid"
    HAVE_LOCK=1
}

drop_lock() {
    [ "$HAVE_LOCK" = 1 ] && rm -rf "$LOCK_PATH"
    HAVE_LOCK=0
}

wrap_up() {
    bring_back
    drop_lock
}

on_term() {
    say WARN "收到终止信号，正在中止并清理"
    if [ -n "$BG_PID" ]; then
        kill "$BG_PID" 2>/dev/null
        wait "$BG_PID" 2>/dev/null
        BG_PID=""
    fi
    wrap_up
    trap - EXIT
    exit 143
}

trap on_term INT TERM
trap wrap_up EXIT

# sleep that a signal can interrupt immediately
pause() {
    sleep "$1" &
    BG_PID=$!
    wait "$BG_PID"
    BG_PID=""
}

# ----------------------------------------------------------------- helpers
has_files() {
    [ -d "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null | head -n 1)" ]
}

# Longest mount point that contains $1; "/" means it lives on the root fs.
mount_of() {
    local want dev mp rest found=""
    want=$(readlink -f "$1" 2>/dev/null || echo "$1")
    while read -r dev mp rest; do
        if [ "$mp" = "/" ]; then
            [ -z "$found" ] && found="/"
            continue
        fi
        case "$want" in
            "$mp"|"$mp"/*) [ "${#mp}" -gt "${#found}" ] && found="$mp" ;;
        esac
    done < /proc/mounts
    echo "$found"
}

on_own_disk() {
    local mp
    mp=$(mount_of "$1")
    [ -n "$mp" ] && [ "$mp" != "/" ]
}

in_window() {
    local h
    h=$(date +%H)
    h=${h#0}
    h=${h:-0}
    if [ "$WIN_FROM" -le "$WIN_TO" ]; then
        [ "$h" -ge "$WIN_FROM" ] && [ "$h" -le "$WIN_TO" ]
    else
        [ "$h" -ge "$WIN_FROM" ] || [ "$h" -le "$WIN_TO" ]
    fi
}

save_stamp() {
    date +%s > "$STAMP_FILE.tmp" && mv -f "$STAMP_FILE.tmp" "$STAMP_FILE"
}

# After a crash / SIGKILL / power loss the container may still be down.
resume_interrupted() {
    [ -f "$PENDING_FILE" ] || return 0
    lock_owner_alive && return 0          # a live pass owns it, hands off
    local name rpid
    name=$(sed -n 1p "$PENDING_FILE" 2>/dev/null)
    rpid=$(num_or "$(sed -n 2p "$PENDING_FILE" 2>/dev/null)" "")
    if [ -n "$rpid" ] && [ "$(cat "/proc/$rpid/comm" 2>/dev/null)" = "rsync" ]; then
        say WARN "发现上次遗留的 rsync 进程 ($rpid)，先终止"
        kill "$rpid" 2>/dev/null
        sleep 2
    fi
    if [ -n "$name" ] && command -v docker >/dev/null 2>&1; then
        say WARN "检测到上次备份被中断，容器可能仍处于停止状态，尝试恢复: $name"
        STOPPED="$name"
        bring_back
    else
        rm -f "$PENDING_FILE"
    fi
}

# ------------------------------------------------------------ one sync pass
check_paths() {
    if [ -z "$SRC" ] || [ -z "$DST" ]; then
        say ERROR "source_dir / dest_dir 未配置"
        return 1
    fi
    case "$DST/" in "$SRC/"*)
        say ERROR "目标目录位于源目录之内，会造成递归同步"
        return 1 ;;
    esac
    case "$SRC/" in "$DST/"*)
        say ERROR "源目录位于目标目录之内，拒绝同步"
        return 1 ;;
    esac
    if [ ! -d "$SRC" ] || [ ! -r "$SRC" ]; then
        say ERROR "源目录不存在或无读取权限: $SRC"
        return 1
    fi
    # an empty source is only acceptable for a hot copy that never deletes
    if ! has_files "$SRC" && { [ "$MODE" = cold ] || [ "$PRUNE" = 1 ]; }; then
        say ERROR "源目录为空或未正确挂载 ($SRC)，已中止同步"
        return 1
    fi
    if [ "$ALLOW_ROOT" != 1 ]; then
        if ! on_own_disk "$SRC"; then
            say ERROR "源目录不在独立挂载的磁盘上 ($SRC)，疑似未挂载，已中止（如确需使用系统盘路径，请在任务中勾选「允许系统盘路径」）"
            return 1
        fi
        if ! on_own_disk "$DST"; then
            say ERROR "目标目录不在独立挂载的磁盘上 ($DST)，疑似备份盘未挂载，已中止以免写满系统盘（如确需使用系统盘路径，请在任务中勾选「允许系统盘路径」）"
            return 1
        fi
    fi
    mkdir -p "$DST" 2>/dev/null
    if [ ! -w "$DST" ]; then
        say ERROR "目标目录无写入权限: $DST"
        return 1
    fi
}

halt_container() {
    local name="$CONTAINER"
    if ! command -v docker >/dev/null 2>&1; then
        say ERROR "配置了 docker_container=$name，但未找到 docker 命令"
        return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        say ERROR "Docker 守护进程不可用，中止本次冷备"
        return 1
    fi
    if ! docker_exists "$name"; then
        say ERROR "容器不存在: $name，中止本次冷备"
        return 1
    fi
    if ! docker_up "$name"; then
        say WARN "容器 $name 当前本就未运行，直接备份，结束后不会擅自启动它"
        return 0
    fi

    say INFO "准备冷备，正在停止 Docker 容器: $name（最长等待 ${STOP_WAIT}s）"
    printf '%s\n' "$name" > "$PENDING_FILE"        # write the note before acting
    docker stop -t "$STOP_WAIT" "$name" >/dev/null 2>&1
    if docker_up "$name"; then
        say ERROR "停止容器失败 ($name)，中止本次冷备"
        rm -f "$PENDING_FILE"
        return 1
    fi
    STOPPED="$name"
    say INFO "Docker 容器已停止: $name"
}

# $1 = reason text, $2 = 1 to stay silent when nothing changed (hot loop)
sync_pass() {
    local why="$1" quiet="$2" opts="-aH --numeric-ids" rc began changed

    if ! take_lock; then
        say WARN "已有同任务备份在执行，跳过本次触发"
        return 0
    fi
    check_paths || { wrap_up; return 1; }
    if [ "$MODE" = cold ] && [ -n "$CONTAINER" ]; then
        halt_container || { wrap_up; return 1; }
    fi

    if [ "$MODE" = hot ]; then
        opts="$opts --itemize-changes"
    elif [ "$LOG_LEVEL" = debug ]; then
        opts="$opts -v"
    fi
    [ "$PRUNE" = 1 ] && opts="$opts --delete"

    [ "$quiet" = 1 ] || say INFO "$why ($SRC -> $DST)"
    began=$(date +%s)
    rsync $opts "$SRC/" "$DST/" > "$OUT_FILE" 2>&1 &
    BG_PID=$!
    [ -n "$STOPPED" ] && printf '%s\n%s\n' "$STOPPED" "$BG_PID" > "$PENDING_FILE"
    wait "$BG_PID"
    rc=$?
    BG_PID=""

    bring_back        # no-op for hot mode / containers we did not stop

    # 24 = some source files vanished while copying, harmless
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ]; then
        if [ "$MODE" = cold ]; then
            save_stamp
            say SUCCESS "冷备完成（耗时 $(( $(date +%s) - began ))s，rsync exit=$rc），已更新时间戳"
            [ "$LOG_LEVEL" = debug ] && tail -n 8 "$OUT_FILE" 2>/dev/null |
                while read -r row; do say DEBUG "rsync: $row"; done
        else
            changed=$(num_or "$(grep -c . "$OUT_FILE" 2>/dev/null)" 0)
            if [ "$changed" -gt 0 ] || [ "$quiet" != 1 ]; then
                say SUCCESS "热备同步完成：${changed} 项变更（耗时 $(( $(date +%s) - began ))s）"
                [ "$LOG_LEVEL" = debug ] && head -n 10 "$OUT_FILE" 2>/dev/null |
                    while read -r row; do say DEBUG "rsync: $row"; done
            fi
        fi
        rm -f "$OUT_FILE"
        drop_lock
        return 0
    fi

    say ERROR "同步失败 (exit=$rc): $(tail -n 20 "$OUT_FILE" 2>/dev/null | tr '\n' ' ')"
    rm -f "$OUT_FILE"
    drop_lock
    return 1
}

# -------------------------------------------------------------------- main
case "$ENABLED" in
    1) ;;
    *) say INFO "任务在配置中被禁用，正常退出"; exit 0 ;;
esac

resume_interrupted

if [ "$RUN_ARG" = once ]; then
    sync_pass "手动触发（忽略周期与夜间窗口）" 0
    exit $?
fi

if [ "$MODE" = hot ]; then
    [ -n "$CONTAINER" ] && say WARN "热备模式不会停止容器，已忽略 docker_container=$CONTAINER"
    say INFO "热备任务启动：每 ${PERIOD}s 同步一次（不停服务、不受夜间窗口限制），源 $SRC → 目标 $DST"
    streak=0
    while :; do
        if sync_pass "热备同步" 1; then
            streak=0
            pause "$PERIOD"
        else
            # back off after failures: 60s, 120s ... capped at 600s
            streak=$((streak + 1))
            nap=$((streak * 60))
            [ "$nap" -gt 600 ] && nap=600
            [ "$nap" -lt "$PERIOD" ] && nap=$PERIOD
            pause "$nap"
        fi
    done
fi

# cold mode ---------------------------------------------------------------
# older builds kept the timestamp on tmpfs; adopt it once
if [ ! -f "$STAMP_FILE" ] && [ -f "$OLD_STAMP_FILE" ]; then
    cp "$OLD_STAMP_FILE" "$STAMP_FILE" 2>/dev/null
fi

say INFO "冷备任务启动：周期 ${PERIOD}s，夜间窗口 ${WIN_FROM}:00-${WIN_TO}:59，源 $SRC → 目标 $DST"
[ -f "$STAMP_FILE" ] || say INFO "尚无备份时间戳，将在最近的夜间窗口执行首次备份"

failed_at=0
while :; do
    now=$(date +%s)
    last=$(num_or "$(cat "$STAMP_FILE" 2>/dev/null)" 0)
    age=$((now - last))
    if [ "$age" -ge "$PERIOD" ] && in_window && [ $((now - failed_at)) -ge "$RETRY_SECS" ]; then
        if [ "$last" -eq 0 ]; then
            why="夜间首次备份"
        else
            why="夜间定时备份触发（距上次 ${age} 秒）"
        fi
        sync_pass "$why" 0 || failed_at=$(date +%s)
    fi
    pause "$POLL_SECS"
done

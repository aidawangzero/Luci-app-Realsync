# luci-app-realsync

基于 OpenWrt / iStoreOS 的**数据同步与夜间冷备** LuCI 应用。用网页界面管理多个 rsync 同步任务，既能对普通目录做**热备**（持续同步），也能对 Docker 容器数据做**冷备**（夜间先停容器、同步完再启动），带运行状态与日志查看。

> **关于本项目的来源**
> 本项目基于一份早期发布在 GitHub 上、面向 OpenWrt 22.03 的 `luci-app-realsync`。原作者账号已无法访问，本项目在原项目的基础上进行了二次开发，支要面对openwrt 25.12版本，早期openwrt版本不再支持。
> 当前版本为适配 **iStoreOS / OpenWrt 25.12**（apk 包管理）的修订版，并在原有基础上重写了同步脚本、补全了热备/冷备两种模式。

---

## 适用场景

- 所有业务都跑在系统盘上，担心系统盘损坏，希望**定期把数据备份到另一块磁盘**，坏了能快速恢复。
- 数据库（MariaDB / MySQL）、PhotoPrism 等 **Docker 应用的数据目录**：需要先停容器才能得到一致的备份。
- 普通目录之间需要**近实时**镜像（照片、文档、配置等）。

## 两种模式

| | 热备 `hot` | 冷备 `cold`（默认） |
|---|---|---|
| 触发 | 每隔「同步周期」秒执行一次，全天候 | 每隔「同步周期」秒到期，且只在**夜间窗口**内执行 |
| 对服务的影响 | 不停止任何服务 | 填了 Docker 容器名时：先停容器 → 同步 → 再启动 |
| 日志 | 没有文件变化时不写日志 | 每次备份写开始/结束 |
| 典型周期 | 2、60（秒） | 82800（≈每天）、604800（每周） |
| 适合 | 普通目录 | 数据库、带数据库文件的 Docker 应用 |



## 主要特性

- LuCI 可视化管理：任务增删改、启停、状态页、日志查看、一键清空日志、重启服务。
- 多任务，每个任务独立配置源/目标目录、周期、模式、容器、是否镜像删除目标多余文件。
- 冷备**安全停启容器**：先确认容器停止才拷贝；任何异常（失败、被终止、重启服务）都会先把容器恢复；即便脚本被强杀，下次服务启动也会自动把容器救回来。
- 多重保护：
  - 源/目标必须位于**独立挂载的磁盘**上，防止备份盘没挂载时把数据写满系统盘（测试时可对单个任务勾选「允许系统盘路径」）。
  - 冷备时源目录为空（疑似掉盘）则拒绝同步，避免用空目录覆盖或清空备份。
  - 拒绝源与目标互相嵌套。
  - 容器原本没在运行，则备份后不会擅自启动它。
- 备份时间戳**持久化**保存，路由器重启不会打乱周期。
- 日志按任务分文件、按大小自动轮转，上限可在全局设置中调整。
- 与 OpenWrt ACL 权限体系集成。

## 依赖与环境

- iStoreOS / OpenWrt 25.12（apk 包管理），已在 iStoreOS 25.12.06 上使用验证。
- `rsync`（安装脚本可自动安装）。
- `docker`：**仅当任务配置了容器名时**需要。
- 本版本**不再依赖 `inotifywait`**。

## 安装 / 卸载

```sh
apk apk update 
apk add git git-http ca-bundle #安装git工具，以便clone项目
git clone https://github.com/aidawangzero/Luci-app-Realsync.git
cd Luci-app-Realsync
chmod +x install_25.12.sh
./install_25.12.sh install      # 安装（已有任务配置不会被覆盖）
./install_25.12.sh uninstall    # 卸载（/etc/realsync 下的时间戳会保留）
```

安装完成后在 LuCI → 服务 → **realsync 数据同步** 中配置。

## 配置说明

### 全局设置

| 选项 | 说明 | 默认 |
|---|---|---|
| 日志级别 | 调试 / 信息 / 警告 / 错误 | 信息 |
| 单个日志上限（MB） | 超过后轮转为 `<任务>.log.1`；每个任务最多占用约 2 倍该值的内存盘空间 | 10 |
| 冷备窗口开始 / 结束（时） | 冷备只在该时段内执行，含结束小时，如 0 和 8 表示 00:00–08:59 | 0 / 8 |

### 任务

在「同步任务」表格底部输入**任务名称**（字母、数字、下划线；同时作为日志文件名），点「添加」，再在新出现的一行里填写其余选项，最后「保存并应用」。

| 选项 | UCI 名 | 说明 |
|---|---|---|
| 启用 | `enabled` | |
| 模式 | `mode` | `hot` 热备 / `cold` 冷备，默认 `cold` |
| 源目录 / 目标目录 | `source_dir` / `dest_dir` | 保存时会检查目录是否存在 |
| 同步周期（秒） | `delay_seconds` | 热备为同步间隔；冷备为两次备份的最短间隔 |
| Docker 容器名 | `docker_container` | 仅冷备有效，留空则当普通目录处理 |
| 镜像删除目标多余文件 | `delete_files` | 开启后等同 `rsync --delete`；默认关闭（只增不删） |
| 允许系统盘路径 | `allow_rootfs` | 默认关闭；仅用于测试或确需在系统盘上同步的情况 |
| 停止等待（秒） | `stop_timeout` | 仅命令行可设，冷备停容器最长等待，默认 120（数据库建议保持较大值） |

示例（`/etc/config/realsync`）：

```
config globals 'settings'
        option log_level 'info'
        option max_log_size_mb '10'
        option window_start '0'
        option window_end '8'

config task 'photo'
        option enabled '1'
        option mode 'cold'
        option source_dir '/mnt/disk1/photoprism'
        option dest_dir '/mnt/disk2/backup/photoprism'
        option delay_seconds '82800'
        option docker_container 'photoprism-app-1'

config task 'docs'
        option enabled '1'
        option mode 'hot'
        option source_dir '/mnt/disk1/docs'
        option dest_dir '/mnt/disk2/backup/docs'
        option delay_seconds '60'
```

## 手动执行与调试

```sh
/usr/bin/realsync.sh <任务名> once     # 立即同步一次，忽略周期与夜间窗口
tail -f /var/log/realsync/<任务名>.log
```

首次使用冷备建议先手动 `once` 跑一遍，确认容器能正常停止、恢复，再交给定时。

## 文件位置

| 路径 | 内容 |
|---|---|
| `/usr/bin/realsync.sh` | 同步脚本 |
| `/etc/init.d/realsync` | procd 服务脚本 |
| `/etc/config/realsync` | 配置 |
| `/var/log/realsync/<任务>.log` | 任务日志（内存盘，重启后清空） |
| `/etc/realsync/<任务>.last` | 冷备上次成功的时间戳（持久） |
| `/etc/realsync/<任务>.pending` | 容器被停止期间存在，用于异常后自动恢复 |

## 冷备工作流程

1. 到期且处于夜间窗口 → 加锁 → 预检（目录、挂载点、非空）。
2. 容器在运行 → 先记录待恢复 → `docker stop -t <stop_timeout>` → 确认已停止。
3. `rsync -aH --numeric-ids` 同步（可选 `--delete`）。
4. 无论成功失败，先启动容器；成功则更新时间戳。
5. 收到终止信号（停止/重启服务）时，会先终止 rsync、恢复容器，再退出。

## 注意事项

- **冷备期间容器会短暂停机**（取决于数据量，通常几十秒到数分钟），请安排在业务低峰。
- 同步是**镜像**，不是带历史版本的备份：源数据被误删、损坏后，下次同步会覆盖掉备份里的好数据。重要数据建议再自行保留历史快照。
- 热备每次都会扫描整个目录树，大目录请放宽周期，避免长期占用磁盘与 CPU。
- 数据库备份的是数据目录的文件级拷贝；若有更高一致性要求，建议另配逻辑导出（如 `mariadb-dump`）。
- 日志在内存盘，重启后丢失；如需长期留存请自行转存。
## 📄 开源协议 (License)

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 协议开源。

- 你可以免费使用、复制、修改和分发本项目代码。
- **前提条件**：如果你修改了代码并进行了二次发布（分发），修改后的项目**必须同样以 GPL-3.0 协议开源**，并保留原作者版权声明。

详情请参阅 [LICENSE](LICENSE) 文件。
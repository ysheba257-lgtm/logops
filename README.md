# logops — 日志分析与巡检平台

Nginx（对外）+ Flask API（自建镜像，非 root）+ MySQL（持久化）三层容器，配合宿主机 Shell 脚本与 cron，
对 nginx 访问日志自动出报告，并定时巡检告警。

环境：Ubuntu 22.04 + Docker 24 + Docker Compose v2

## 三条命令

```bash
git clone <仓库地址> logops && cd logops
./init.sh        # 检查依赖、建目录、生成带随机密码的 .env（可重复执行）
./deploy.sh      # 构建 → 启动 → 等待 healthy → 出报告 → 打印访问地址
```

部署完成后浏览器打开 `http://<主机IP>:8080/`（端口来自 `.env` 的 `WEB_PORT`）。

## 目录结构

```
logops/
├── init.sh            M1 初始化：依赖检查、目录、.env（随机密码，不覆盖）
├── analyze.sh         M2 日志分析：report.md + summary.csv（6 类指标）
├── check.sh           M5 巡检：磁盘/内存/容器/端口，异常写 alert.log 并 exit 1
├── deploy.sh          M5 一键部署：build → up → healthy → analyze，失败回滚
├── Dockerfile         M3 api 镜像（python:3.12-slim，非 root，HEALTHCHECK，离线安装依赖）
├── compose.yml        M4 web + api + db，卷 / 网络 / healthcheck / 日志 max-size
├── Makefile           选做 5：make build / up / check / report
├── .env.example       环境变量模板（只有占位符，无真实密码）
├── api/               Flask 代码、requirements.txt、wheels/（离线依赖包）
├── tools/
│   ├── traffic.sh     模拟访问：向 nginx 发真实请求，故意制造 404 / 5xx
│   ├── offline.sh     断网准备：save / load 基础镜像
│   ├── cron.sh        安装 / 移除 crontab（幂等）
│   ├── rotate.sh      选做 2：日志归档与按天清理（保留 7 天）
│   └── db-backup.sh   选做 3：数据库备份、恢复与恢复演练
├── conf/
│   ├── nginx.conf     nginx 站点配置（combined 日志格式、/api 反代、/report 报告目录）
│   ├── html/          选做 4：静态看板（读取 summary.csv，无 CDN）
│   ├── init.sql       建表语句
│   ├── crontab.template
│   └── images.txt     基础镜像清单
├── data/logs/         nginx access.log / error.log、alert.log、cron.log（可写挂载）
├── out/               report.md、summary.csv、history/（不入库）
└── docs/设计报告.md
```

## 架构与数据流

```
            宿主机 :8080（唯一对外端口）
                    │
  ┌─────────────────▼────────────────┐ frontend 网络
  │ web  nginx:1.25-alpine           │──── /api/* ────► api  logops-api:1.0 (Flask+gunicorn, uid 10001)
  │  /         看板 conf/html        │                     │ backend 网络（internal，不出网）
  │  /report/  ← out/  (ro)          │                     ▼
  │  日志 → data/logs/access.log (rw)│                 db  mysql:8.0  ── 卷 db_data
  └──────────────────────────────────┘

tools/traffic.sh ──HTTP──► nginx ──写──► data/logs/access.log ──► analyze.sh ──► out/report.md, summary.csv ──► 看板
cron: check.sh(5 分钟) / traffic.sh(每小时) / analyze.sh(每小时) / db-backup(每天) / rotate(每天)
```

## 各脚本用法

所有脚本都支持 `--help`；参数错误打印用法并 `exit 2`；运行失败 `exit 1`；可被 cron 直接调用（内部 `cd` 到仓库目录、写绝对路径）。

| 命令 | 说明 |
|---|---|
| `./init.sh` | 第二次执行输出"已存在，跳过"，不修改 `.env` |
| `./analyze.sh --log data/logs/access.log --top 10 --out out [--by minute]` | `--log` 必填；`--top` 默认 10；`--out` 默认 `out/`；`--by` 趋势粒度 hour（默认）/ minute；支持 `.gz` |
| `make demo [N=3000]` | 现场演示一条命令：当场产生 N 条请求 → 按分钟分析 → 打印关键指标（约 20 秒） |
| `./check.sh [--disk 80] [--mem 90] [-q]` | 阈值默认取 `.env`；异常写 `data/logs/alert.log` 并 exit 1 |
| `./deploy.sh [--build] [--timeout 300]` | 镜像已存在则跳过构建，`--build` 强制重建 |
| `tools/traffic.sh -n 500 --404 15 --5xx 8 -c 10` | 产生 500 个真实请求，约 15% 为 404、8% 为 5xx |
| `tools/cron.sh install` | 安装定时任务（重复执行不会重复添加） |
| `tools/offline.sh save` / `load` / `status` | 断网准备 |
| `tools/db-backup.sh backup` / `drill` | 备份 / 恢复演练 |
| `tools/rotate.sh --keep 7 [--rotate-access]` | 清理 7 天前的报告、归档与备份 |

### 5xx 是怎么产生的

| 状态码 | 来源 |
|---|---|
| 500 | `GET /api/error`（Flask 故意返回） |
| 503 | `GET /api/error?code=503` |
| 504 | `GET /api/slow?sec=5`：api 睡 5 秒，超过 nginx `proxy_read_timeout 3s` |
| 502 | 手动停掉 api：`docker compose stop api && tools/traffic.sh -n 20; docker compose start api` |

## 准备 10 万行日志（第 1 周要求）

```bash
tools/traffic.sh -n 100000 -c 20     # 2 核 2G 实测约 10 分钟（上限约 200–250 请求/秒），务必提前跑
tools/cron.sh install                # 之后每小时自动追加 500 条，积累"按小时趋势"
wc -l data/logs/access.log
```

## 断网准备（验收机可能不联网）

1. Python 依赖已离线化在 `api/wheels/`（x86_64 与 arm64 均有），Dockerfile 用 `pip install --no-index --find-links`，构建不访问 PyPI。
2. 在**联网**机器上执行一次：
   ```bash
   ./deploy.sh                 # 先构建出 logops-api:1.0
   tools/offline.sh save       # 拉取并保存 nginx / mysql / python 基础镜像与 api 镜像到 images/*.tar
   ```
   把整个目录（含 `images/`，约 1GB）拷到 U 盘。
3. 现场：`./init.sh` 会在本地缺镜像时自动 `docker load`；`./deploy.sh` 发现镜像已存在就跳过构建。
4. 看板是纯静态页面，不引用任何 CDN。

## 验收清单对照

| # | 验收项 | 怎么验证 |
|---|---|---|
| 1 | README 三条命令 | 见本文开头 |
| 2 | init.sh 幂等 | `./init.sh; ./init.sh` 第二次全部"已存在，跳过"；`md5sum .env` 前后一致 |
| 3 | 依赖检查 | 无 docker 时输出"缺少依赖: docker"并 `echo $?` 为 1 |
| 4 | analyze.sh 参数 | `./analyze.sh; echo $?` → 用法 + 2；`./analyze.sh --help` |
| 5 | 指标正确 | report.md 末尾"手工核对命令"可直接复制执行比对 |
| 6 | 报表完整 | report.md 第 1–6 节；summary.csv 三列，Excel 可直接打开 |
| 7 | 镜像可用 | `docker images logops-api`（约 150MB）；`curl localhost:8080/api/hello` |
| 8 | 非 root | `docker exec logops-api whoami` → `app` |
| 9 | 健康检查 | `docker compose ps` 三个服务均 `(healthy)` |
| 10 | 数据持久化 | `docker compose restart` 后 `curl localhost:8080/api/stats` 计数不变、`data/logs`、`out/` 仍在 |
| 11 | 巡检告警 | `docker stop logops-web; ./check.sh; echo $?` → 1，`tail data/logs/alert.log` |
| 12 | 一键部署 | `./deploy.sh` 结尾打印用时（离线镜像就绪时约 1–2 分钟，主要是 MySQL 首次初始化） |

## 现场演示脚本（8 分钟）

```bash
# 1. 仓库结构
git log --oneline | head -20 ; tree -L 2 -I 'wheels' ; head -12 README.md
# 2. init 两次
./init.sh ; ./init.sh
# 3. 当场产生流量并分析（10 万行已提前准备好；现场只追加 3000 条，约 20 秒）
make demo                      # = traffic.sh -n 3000 -c 50 --404 15 --5xx 8 + analyze.sh --by minute
#    按分钟趋势里最后一两分钟的请求数会明显升高，就是刚才当场产生的流量
less out/report.md ; column -s, -t < out/summary.csv | head -30
#    老师随机指一个指标 → 复制 report.md 末尾的手工核对命令执行
# 4. 部署
./deploy.sh                    # 浏览器打开 http://<IP>:8080/
docker compose ps ; docker exec logops-api whoami
# 5. 制造故障
docker stop logops-web ; ./check.sh ; echo "exit=$?" ; tail -n 5 data/logs/alert.log
docker start logops-web
# 6. 数据落在哪
docker inspect -f '{{range .Mounts}}{{.Type}}  {{.Source}} -> {{.Destination}}{{println}}{{end}}' logops-web logops-db
docker compose restart ; curl -s localhost:8080/api/stats   # 计数不丢
```

## 答辩要点速查

- **init.sh 为什么不覆盖 .env？** `if [[ -f .env ]]; then log '.env 已存在，跳过'` 这一分支只打印不写入；生成时先写临时文件再 `mv`，不会留下半个 .env。
- **grep 无匹配怎么办？** `grep` 无匹配返回 1，在 `set -e` 下会让脚本退出。计数统一用 `awk '... {c++} END {print c+0}'`，无匹配输出 0 且返回 0。同理不用 `| head`：head 提前退出使上游收到 SIGPIPE，在 `pipefail` 下返回 141，改用 `awk 'NR<=n'`。
- **日志是 .gz？** analyze.sh 取快照时已按扩展名分支：`*.gz) gzip -dc`，其余逻辑不变。
- **为什么 python:3.12-slim 不用 alpine？** alpine 用 musl libc，manylinux 二进制 wheel 装不上，需要现场编译（断网不可行）；slim 约 150MB 已满足 < 300MB。
- **whoami 是谁？** Dockerfile 中 `useradd --uid 10001 app` + `USER app`，所以是 `app`。nginx/mysql 是官方镜像，老师说明不要求改。
- **healthcheck 查什么？为什么用 wget？** web：`/healthz`（nginx 自身，`access_log off` 不污染日志）；api：`/api/health` 执行 `SELECT 1`，连得上数据库才算 healthy；db：`mysqladmin ping`。nginx:alpine 里只有 busybox 的 wget，没有 curl；python-slim 两者都没有，所以用 python 标准库。
- **depends_on 能保证 db 就绪吗？** 不能，它只保证启动顺序。我们用 `condition: service_healthy` + db 的 healthcheck。另外 nginx 用 Docker DNS 运行时解析 api，api 挂了 nginx 也能启动，只对 /api 返回 502。
- **down 与 down -v？** `down` 删除容器和网络，卷 `db_data` 保留；`down -v` 连卷一起删，数据库数据丢失。验收时只执行 `down`；deploy.sh 回滚也只用 `down`。
- **cron 为什么写绝对路径？** cron 的 PATH 只有 `/usr/bin:/bin`、工作目录是 `$HOME`；脚本内部 `cd` 到仓库并补全 PATH，输出重定向到 `data/logs/cron.log`。
- **阈值怎么定？** 磁盘 80%：留出余量给日志增长与 MySQL；内存 90%：Linux 会把空闲内存用作缓存，所以用 `MemAvailable` 计算，避免把缓存误判为占用。

## 分工表

| 成员 | 负责模块 | 主要文件 |
|---|---|---|
| （姓名） | M1 初始化 + 仓库规范 + 断网准备 | init.sh, tools/offline.sh, .gitignore |
| （姓名） | M2 日志分析 + 流量生成 | analyze.sh, tools/traffic.sh |
| （姓名） | M3 镜像 + API | Dockerfile, api/ |
| （姓名） | M4 编排 + nginx + 看板 | compose.yml, conf/ |
| （姓名） | M5 巡检 + 部署 + cron | check.sh, deploy.sh, tools/cron.sh |
| （姓名） | 选做 + 文档 | tools/db-backup.sh, tools/rotate.sh, Makefile, docs/ |

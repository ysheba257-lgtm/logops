# 选做 5：Makefile 封装常用操作（底层仍是同名 shell 脚本）
.PHONY: help init build up deploy check report traffic demo down ps logs backup

# 现场演示当场生成的请求数，可覆盖：make demo N=5000
N ?= 3000

help:
	@echo "make init | build | up | deploy | check | report | traffic | demo [N=3000] | down | ps | logs | backup"

init:
	./init.sh

build:
	docker compose build api

up:
	docker compose up -d

deploy:
	./deploy.sh

check:
	./check.sh

report:
	./analyze.sh --log data/logs/access.log --top 10 --out out

traffic:
	./tools/traffic.sh -n 500

# 现场演示：当场产生 N 条真实请求（含 404/5xx）→ 按分钟分析 → 打印关键结果（约 20 秒）
demo:
	./tools/traffic.sh -n $(N) -c 50 --404 15 --5xx 8
	./analyze.sh --log data/logs/access.log --top 10 --out out --by minute
	@echo; sed -n '/^## 1\./,/^## 3\./p' out/report.md | grep -v '^## 3'
	@awk '/^按类别汇总/{p=1} /^## 5\./{p=0} p' out/report.md
	@grep '^5xx 共' out/report.md
	@awk '/^## 6\./{p=1} /^## 附/{p=0} p' out/report.md | tail -n 12
	@echo; echo "浏览器查看: 看板 /  报告 /report/report.md  CSV /report/summary.csv"

down:
	docker compose down    # 不加 -v：数据库卷保留

ps:
	docker compose ps

logs:
	docker compose logs --tail=50

backup:
	./tools/db-backup.sh backup

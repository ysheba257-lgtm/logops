# 选做 5：Makefile 封装常用操作（底层仍是同名 shell 脚本）
.PHONY: help init build up deploy check report traffic down ps logs backup

help:
	@echo "make init | build | up | deploy | check | report | traffic | down | ps | logs | backup"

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

down:
	docker compose down    # 不加 -v：数据库卷保留

ps:
	docker compose ps

logs:
	docker compose logs --tail=50

backup:
	./tools/db-backup.sh backup

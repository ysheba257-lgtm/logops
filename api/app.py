"""logops-api：一个最小的 Flask 服务，经 nginx 反向代理对外。

接口一览（都挂在 /api/ 下，nginx 负责转发）：
  GET /api/ping              存活检查，不碰数据库（镜像 HEALTHCHECK 用）
  GET /api/health            就绪检查，SELECT 1 连数据库（compose healthcheck 用）
  GET /api/hello             返回主机名与运行用户（演示非 root）
  GET /api/visit             写一条访问记录到 MySQL，返回累计条数（演示持久化）
  GET /api/stats             访问记录统计
  GET /api/items?page=N      分页查看访问记录
  GET /api/error[?code=5xx]  故意返回 5xx（默认 500），用于制造 5xx 日志
  GET /api/slow?sec=N        故意慢响应；超过 nginx proxy_read_timeout(3s) 时 nginx 返回 504

数据库连接参数全部来自环境变量（compose 从 .env 注入），代码中不含任何密码。
"""
import getpass
import os
import socket
import time
from datetime import datetime

import pymysql
from flask import Flask, jsonify, request

app = Flask(__name__)


def get_conn():
    return pymysql.connect(
        host=os.environ.get("DB_HOST", "db"),
        port=int(os.environ.get("DB_PORT", "3306")),
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        database=os.environ["DB_NAME"],
        charset="utf8mb4",
        connect_timeout=3,
        read_timeout=5,
        write_timeout=5,
        autocommit=True,
        cursorclass=pymysql.cursors.DictCursor,
    )


def client_ip():
    return request.headers.get("X-Real-IP", request.remote_addr or "")


def to_json_row(row):
    return {k: (v.isoformat(sep=" ") if isinstance(v, datetime) else v) for k, v in row.items()}


@app.get("/api/ping")
def ping():
    return jsonify(status="ok")


@app.get("/api/health")
def health():
    try:
        with get_conn() as conn, conn.cursor() as cur:
            cur.execute("SELECT 1 AS ok")
            cur.fetchone()
        return jsonify(status="ok", db="up")
    except Exception as exc:  # noqa: BLE001 - 健康检查需要吞掉所有异常并报告
        return jsonify(status="error", db="down", detail=str(exc)[:200]), 503


@app.get("/api/hello")
def hello():
    return jsonify(
        service="logops-api",
        hostname=socket.gethostname(),
        user=getpass.getuser(),
        uid=os.getuid(),
        time=datetime.now().isoformat(timespec="seconds"),
    )


@app.get("/api/visit")
def visit():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "INSERT INTO visits (path, client_ip, user_agent) VALUES (%s, %s, %s)",
            (request.full_path[:255], client_ip()[:45], request.headers.get("User-Agent", "")[:255]),
        )
        cur.execute("SELECT COUNT(*) AS total FROM visits")
        total = cur.fetchone()["total"]
    return jsonify(recorded=True, total=total)


@app.get("/api/stats")
def stats():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) AS total, MIN(created_at) AS first_at, MAX(created_at) AS last_at FROM visits")
        row = cur.fetchone()
    return jsonify(to_json_row(row))


@app.get("/api/items")
def items():
    page = max(1, min(request.args.get("page", 1, type=int) or 1, 1000))
    size = 10
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT id, path, client_ip, created_at FROM visits ORDER BY id DESC LIMIT %s OFFSET %s",
            (size, (page - 1) * size),
        )
        rows = [to_json_row(r) for r in cur.fetchall()]
    return jsonify(page=page, size=size, items=rows)


@app.get("/api/error")
def error():
    code = request.args.get("code", 500, type=int)
    if code is None or not 500 <= code <= 599:
        code = 500
    app.logger.error("故意制造的错误: code=%s ip=%s", code, client_ip())
    return jsonify(error="intentional error for log analysis", code=code), code


@app.get("/api/slow")
def slow():
    sec = request.args.get("sec", 1.0, type=float)
    sec = max(0.0, min(sec if sec is not None else 1.0, 10.0))
    time.sleep(sec)
    return jsonify(slept=sec)


if __name__ == "__main__":  # 本地调试用；容器内由 gunicorn 启动
    app.run(host="127.0.0.1", port=5000)

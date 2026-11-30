"""gunicorn 配置：worker 数从环境变量读取（来自 .env）。"""
import os

bind = "0.0.0.0:5000"
workers = int(os.environ.get("API_WORKERS", "2"))
worker_class = "gthread"
threads = 4              # /api/slow 会阻塞，线程模式避免拖垮整个 worker
timeout = 30
worker_tmp_dir = "/dev/shm"
accesslog = "-"          # 输出到 stdout，由 docker json-file 驱动收集（已配 max-size）
errorlog = "-"

# One process per pod: Python's GIL caps a process at ~1 CPU, so we scale with
# replicas (HPA) instead of workers. That also keeps prometheus_client in plain
# single-process mode. Threads let /healthz and /metrics answer while quotes burn CPU.
bind = "0.0.0.0:8080"
workers = 1
worker_class = "gthread"
threads = 8
timeout = 30
graceful_timeout = 20  # in-flight requests finish after SIGTERM (pod grace period is 30s)
accesslog = None
worker_tmp_dir = "/dev/shm"     # heartbeat file; works with readOnlyRootFilesystem
control_socket_disable = True   # gunicorn 27 control socket wants a writable $HOME; not needed

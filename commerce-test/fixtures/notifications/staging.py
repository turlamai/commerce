"""Verify the notification workflow across processes with a loopback receiver."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess
import sys
import threading


def main(racket, directory):
    work = Path(directory).resolve()
    if not work.is_dir() or any(work.iterdir()):
        raise SystemExit("the staging drill requires an empty private directory")
    os.umask(0o077)
    script = Path(__file__).resolve().with_name("worker.rkt")
    source = script.parents[3]
    env = dict(os.environ, PLTCOLLECTS=f"{source}{os.pathsep}{os.environ.get('PLTCOLLECTS', '')}")
    database = work / "commerce.sqlite"
    external = work / "receiver.sqlite"
    with contextlib.closing(sqlite3.connect(external)) as connection, connection:
        connection.execute("CREATE TABLE requests (operation_key TEXT, result TEXT)")
        connection.execute("CREATE TABLE deliveries (operation_key TEXT PRIMARY KEY)")
    sent = threading.Event()
    release = threading.Event()

    class Receiver(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            key = self.headers["Idempotency-Key"]
            mode = self.path.strip("/")
            with contextlib.closing(sqlite3.connect(external)) as connection, connection:
                connection.execute("INSERT INTO requests VALUES (?,?)", (key, mode))
                if mode in ("accept", "lose-response"):
                    # Plain INSERT detects any duplicate business effect.
                    connection.execute("INSERT INTO deliveries VALUES (?)", (key,))
            if mode == "lose-response":
                sent.set()
                release.wait(20)
            self.send_response({"accept": 204, "lose-response": 204, "retry": 503, "unknown": 500}[mode])
            self.end_headers()

    def child(now, *args):
        return [racket, str(script), str(database), str(now), *args]

    def invoke(now, *args):
        output = subprocess.check_output(child(now, *args), env=env, text=True, timeout=40)
        return json.loads(output)

    def read_result(process):
        if not select.select([process.stdout], [], [], 40)[0]:
            raise TimeoutError("worker did not produce a result")
        return json.loads(process.stdout.readline())

    @contextlib.contextmanager
    def start(now, *args):
        with subprocess.Popen(child(now, *args), env=env, text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            try:
                yield process
            finally:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=10)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Receiver)

    def start_work(now, mode, stack):
        process = stack.enter_context(start(now, "work", str(server.server_port), mode))
        assert read_result(process) == "ready"
        return process

    def run(now, mode):
        with contextlib.ExitStack() as stack:
            process = start_work(now, mode, stack)
            process.stdin.write("\n")
            process.stdin.flush()
            result = read_result(process)
            assert process.wait(timeout=10) == 0
            return result

    def receiver_counts(key):
        with contextlib.closing(sqlite3.connect(external)) as connection:
            return tuple(connection.execute(f"SELECT count(*) FROM {table} WHERE operation_key=?", (key,))
                         .fetchone()[0] for table in ("requests", "deliveries"))

    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        assert invoke(100, "seed", "retry-order")
        assert run(100, "retry") == "pending"
        assert run(129, "accept") is False
        assert run(130, "retry") == "pending"
        assert run(189, "accept") is False
        assert run(190, "retry") == "dead"
        dead, = invoke(190, "exceptions")
        assert (dead["status"], dead["attempts"], dead["failure"]) == ("dead", 3, "retry-exhausted")
        assert invoke(191, "resolve", dead["operation_key"], "redrive") == "pending"
        assert run(191, "accept") == "delivered"
        assert receiver_counts(dead["operation_key"]) == (4, 1)
        print("transactional queue, 30s/60s eligibility, dead letter and stable-key redrive: PASS", flush=True)

        assert invoke(200, "seed", "lease-order")
        with start(200, "hold-claim") as owner:
            leased_key = read_result(owner)
            assert leased_key
            owner.kill()
            owner.wait(timeout=10)
        assert run(201, "accept") is False
        with contextlib.ExitStack() as stack:
            workers = [start_work(202, "accept", stack) for _ in range(2)]
            for worker in workers:
                worker.stdin.write("\n")
                worker.stdin.flush()
            results = [read_result(worker) for worker in workers]
            assert results.count("delivered") == 1 and results.count(False) == 1
            assert all(worker.wait(timeout=10) == 0 for worker in workers)
        assert receiver_counts(leased_key) == (1, 1)
        print("killed pre-send worker, lease reclaim and two competing workers: PASS", flush=True)

        assert invoke(300, "seed", "lost-response-order")
        with contextlib.ExitStack() as stack:
            worker = start_work(300, "lose-response", stack)
            worker.stdin.write("\n")
            worker.stdin.flush()
            assert sent.wait(15)
            worker.kill()
            worker.wait(timeout=10)
            release.set()
        assert run(302, "accept") is False
        review, = invoke(302, "exceptions")
        assert (review["status"], review["attempts"], review["failure"]) == (
            "review", 1, "dispatch-lease-expired"
        )
        key = review["operation_key"]
        assert receiver_counts(key) == (1, 1)
        assert invoke(303, "resolve", key, "confirmed-delivered") == "delivered"
        assert run(303, "accept") is False
        assert receiver_counts(key) == (1, 1)

        assert invoke(400, "seed", "unknown-order")
        assert run(400, "unknown") == "review"
        unknown, = invoke(400, "exceptions")
        assert receiver_counts(unknown["operation_key"]) == (1, 0)
        assert invoke(401, "resolve", unknown["operation_key"], "confirmed-not-sent") == "pending"
        assert run(401, "accept") == "delivered"
        assert receiver_counts(unknown["operation_key"]) == (2, 1)
        assert invoke(402, "exceptions") == []
        with contextlib.closing(sqlite3.connect(database)) as connection:
            assert connection.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            assert connection.execute("SELECT count(*) FROM commerce_issuance_outbox").fetchone() == (4,)
            assert connection.execute("SELECT count(*) FROM commerce_order_notification").fetchone() == (4,)
            assert connection.execute("SELECT count(*) FROM commerce_operator_audit").fetchone() == (3,)
        print("lost response after accepted delivery, no duplicate, both reconciliation decisions, and audit: PASS",
              flush=True)
    finally:
        release.set()
        server.shutdown()
        server.server_close()
        thread.join(timeout=10)


if __name__ == "__main__":
    main(*sys.argv[1:])

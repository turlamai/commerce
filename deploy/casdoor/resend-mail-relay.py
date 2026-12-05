from email.message import EmailMessage
from email.utils import formatdate, make_msgid, parseaddr
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from datetime import datetime, timezone
import re
import sqlite3
import time
import os
from pathlib import Path
import smtplib
import ssl

SENDER = "no-reply@notify.jrtx.site"

def consume_daily_budget(database, max_daily):
    now = datetime.now(timezone.utc)
    day = now.date().isoformat()
    with sqlite3.connect(database, isolation_level="IMMEDIATE") as db:
        db.execute("create table if not exists daily_budget (day text primary key, count integer not null)")
        cursor = db.execute("""
            insert into daily_budget (day,count) values (?,1)
            on conflict(day) do update set count=count+1 where count < ?
        """, (day, max_daily))
        return cursor.rowcount == 1


class MailRelay(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        self.reply(204 if self.path == "/health" else 404)

    def do_POST(self):
        if self.path != "/send":
            return self.reply(404)
        if self.headers.get_content_type() != "application/json":
            return self.reply(415)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 65536:
                return self.reply(413)
            payload = json.loads(self.rfile.read(size))
            recipient = payload.get("toAddress")
            if payload.get("fromAddress") != SENDER or not isinstance(recipient, str):
                return self.reply(403)
            if len(recipient) > 254 or not re.fullmatch(r"[^@\s<>,;]+@[^@\s<>,;]+", recipient) or parseaddr(recipient) != ("", recipient):
                return self.reply(400)
            if self.server.recipient and recipient != self.server.recipient:
                return self.reply(403)
            subject, content = payload["subject"], payload["content"]
            if not isinstance(content, str) or not isinstance(subject, str):
                return self.reply(400)
            message = EmailMessage()
            message["From"] = SENDER
            message["To"] = recipient
            message["Subject"] = subject
            message["Date"] = formatdate()
            message["Message-ID"] = make_msgid(domain="notify.jrtx.site")
            message.set_content(content, subtype="html")
        except (AttributeError, KeyError, TypeError, ValueError):
            return self.reply(400)
        now = time.monotonic()
        if self.server.budget:
            if now - self.server.last_send < 0.6 or not consume_daily_budget(self.server.budget, self.server.daily_limit):
                return self.reply(429)
        self.server.last_send = now
        try:
            with smtplib.SMTP_SSL("smtp.resend.com", 465, timeout=10, context=ssl.create_default_context()) as smtp:
                smtp.login("resend", self.server.key)
                smtp.send_message(message)
        except (OSError, smtplib.SMTPException) as error:
            print("Resend SMTP error:", type(error).__name__, getattr(error, "smtp_code", ""), flush=True)
            return self.reply(502)
        print("Accepted by Resend SMTP", flush=True)
        self.reply(200)

if __name__ == "__main__":
    key = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "resend-key").read_text().strip()
    if not key.startswith("re_"):
        raise SystemExit("Invalid SMTP credential")
    recipient = os.environ.get("CASDOOR_TEST_MAIL_RECIPIENT")
    if recipient:
        budget = None
        daily_limit = 0
    else:
        budget = str(Path(os.environ["STATE_DIRECTORY"]) / "mail-budget.db")
        daily_limit = int(os.environ["CASDOOR_MAIL_DAILY_LIMIT"])
        if not 1 <= daily_limit <= 100:
            raise SystemExit("Invalid mail budget")

    port = int(os.environ.get("CASDOOR_MAIL_PORT", "18754"))
    with HTTPServer(("127.0.0.1", port), MailRelay) as server:
        server.key = key
        server.recipient = recipient
        server.last_send = float("-inf")
        server.budget = budget
        server.daily_limit = daily_limit
        server.serve_forever()

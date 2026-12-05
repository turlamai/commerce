from email.message import EmailMessage
from email.utils import formatdate, make_msgid
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import smtplib
import ssl

SENDER = "no-reply@notify.jrtx.site"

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
            if payload.get("fromAddress") != SENDER or payload.get("toAddress") != self.server.recipient:
                return self.reply(403)
            subject, content = payload["subject"], payload["content"]
            if not isinstance(content, str) or not isinstance(subject, str):
                return self.reply(400)
            message = EmailMessage()
            message["From"] = SENDER
            message["To"] = self.server.recipient
            message["Subject"] = subject
            message["Date"] = formatdate()
            message["Message-ID"] = make_msgid(domain="notify.jrtx.site")
            message.set_content(content, subtype="html")
        except (AttributeError, KeyError, TypeError, ValueError):
            return self.reply(400)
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
    with HTTPServer(("127.0.0.1", 18754), MailRelay) as server:
        server.key = key
        server.recipient = os.environ["CASDOOR_TEST_MAIL_RECIPIENT"]
        server.serve_forever()

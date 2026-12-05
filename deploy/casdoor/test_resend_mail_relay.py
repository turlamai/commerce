from http.client import HTTPConnection
from http.server import HTTPServer
from pathlib import Path
import json
import runpy
import smtplib
import tempfile
import threading
import unittest
from unittest.mock import patch

relay = runpy.run_path(str(Path(__file__).with_name("resend-mail-relay.py")))
SENDER = relay["SENDER"]
RECIPIENT = "qa@example.test"


class RelayTest(unittest.TestCase):
    def setUp(self):
        self.server = HTTPServer(("127.0.0.1", 0), relay["MailRelay"])
        self.server.recipient = RECIPIENT
        self.server.key = "synthetic"
        self.server.budget = None
        self.server.last_send = float("-inf")
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.thread.join)
        self.addCleanup(self.server.shutdown)

    def post(self, sender=SENDER, recipient=RECIPIENT):
        conn = HTTPConnection(*self.server.server_address, timeout=3)
        try:
            conn.request("POST", "/send", json.dumps({
                "fromAddress": sender, "toAddress": recipient,
                "subject": "Registration code", "content": "<p>Test message</p>",
            }), {"Content-Type": "application/json"})
            return conn.getresponse().status
        finally:
            conn.close()

    @patch("smtplib.SMTP_SSL")
    def test_configured_sender_and_recipient_reach_smtp(self, smtp_ssl):
        self.assertEqual(self.post(), 200)
        smtp = smtp_ssl.return_value.__enter__.return_value
        smtp.login.assert_called_once_with("resend", "synthetic")
        message, = smtp.send_message.call_args.args
        self.assertEqual(message["From"], SENDER)
        self.assertEqual(message["To"], RECIPIENT)

    @patch("smtplib.SMTP_SSL")
    def test_other_addresses_never_reach_smtp(self, smtp_ssl):
        self.assertEqual(self.post(recipient="other@example.test"), 403)
        self.assertEqual(self.post(sender="other@example.test"), 403)
        smtp_ssl.assert_not_called()

    @patch("smtplib.SMTP_SSL")
    def test_production_budget_survives_a_new_handler(self, smtp_ssl):
        with tempfile.TemporaryDirectory() as directory:
            self.server.recipient = None
            self.server.budget = str(Path(directory) / "budget.db")
            self.server.daily_limit = 1
            self.assertEqual(self.post(recipient="first@example.test"), 200)
            self.server.last_send = float("-inf")
            self.assertEqual(self.post(recipient="second@example.test"), 429)
        smtp_ssl.assert_called_once()

    @patch("smtplib.SMTP_SSL")
    def test_production_rejects_multiple_recipients_in_one_field(self, smtp_ssl):
        self.server.recipient = None
        self.assertEqual(self.post(recipient="a@example.test,b@example.test"), 400)
        smtp_ssl.assert_not_called()

    @patch("smtplib.SMTP_SSL", side_effect=smtplib.SMTPAuthenticationError(535, b"denied"))
    def test_smtp_failure_returns_error(self, _):
        self.assertEqual(self.post(), 502)


if __name__ == "__main__":
    unittest.main()

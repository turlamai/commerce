from http.client import HTTPConnection
from http.server import HTTPServer
from pathlib import Path
import json
import runpy
import smtplib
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

    @patch("smtplib.SMTP_SSL", side_effect=smtplib.SMTPAuthenticationError(535, b"denied"))
    def test_smtp_failure_returns_error(self, _):
        self.assertEqual(self.post(), 502)


if __name__ == "__main__":
    unittest.main()

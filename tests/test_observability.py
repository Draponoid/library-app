import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path
from unittest.mock import patch

from app import create_app


class Observability(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.client = create_app(dict(SECRET_KEY='x'*40, DATABASE=str(Path(tmp.name)/'test.db'))).test_client()

    def test_log_allowlist(self):
        out = io.StringIO()
        marker = 'DO_NOT_LOG_888'
        with redirect_stdout(out), redirect_stderr(out):
            self.client.post('/api/auth/login?key='+marker, json={'password': marker},
                             headers={'Authorization': marker, 'X-Request-ID': marker})
            response = self.client.get('/'+marker)
            with patch('app.db', side_effect=ValueError(marker)):
                self.client.get('/health')
        self.assertNotIn(marker, out.getvalue())
        events = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(events[1]['request_id'], response.headers['X-Request-ID'])
        self.assertEqual(events[2]['event'], 'application_error')
        self.assertEqual(len({e['request_id'] for e in events}), 3)
        for event in events:
            self.assertEqual(set(event), set('time level event route method result request_id duration_ms'.split()))

    def test_db_failure_and_recovery(self):
        get = self.client.get
        self.assertIn(b'library_ready 1.0', get('/metrics').data)
        with patch('sqlite3.connect', side_effect=sqlite3.OperationalError('offline')):
            self.assertEqual(get('/health').status_code, 503)
            data = get('/metrics').data
            self.assertIn(b'library_ready 0.0', data)
            self.assertIn(b'library_active_loans NaN', data)
            self.assertIn(b'library_errors_total{category="5xx"} 1.0', data)
        self.assertEqual(get('/health').status_code, 200)
        self.assertIn(b'library_ready 1.0', get('/metrics').data)

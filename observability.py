"""Allowlisted request events and a registry per application process."""
import json
import logging
import time
import uuid
from datetime import datetime, timezone

from flask import Response, g, request
from prometheus_client import CollectorRegistry, Counter, Gauge, Histogram, generate_latest, CONTENT_TYPE_LATEST


def install(app, db, db_errors):
    logging.getLogger('werkzeug').disabled = True
    registry = CollectorRegistry()
    requests = Counter('library_requests', 'HTTP responses', ['route', 'status'], registry=registry)
    errors = Counter('library_errors', 'HTTP failures', ['category'], registry=registry)
    duration = Histogram('library_response_seconds', 'Time to response', registry=registry)
    ready = Gauge('library_ready', 'Database and schema accessible', registry=registry)
    active = Gauge('library_active_loans', 'Books currently on loan', registry=registry)
    for category in ('4xx', '5xx'):
        errors.labels(category)

    @app.before_request
    def begin():
        g.started = time.monotonic()
        g.request_id = uuid.uuid4().hex

    @app.after_request
    def finish(response):
        elapsed = time.monotonic() - g.started
        route = request.url_rule.rule if request.url_rule else 'unmatched'
        status = response.status_code
        response.headers['X-Request-ID'] = g.request_id
        if route != '/metrics':
            requests.labels(route, str(status)).inc()
            if status >= 400:
                errors.labels(f'{status // 100}xx').inc()
            if route != '/health':
                duration.observe(elapsed)
        cause = g.get('failure')
        if route != '/metrics' or cause:
            print(json.dumps(dict(
                time=datetime.now(timezone.utc).isoformat(),
                level='ERROR' if cause or status >= 500 else 'WARN' if status >= 400 else 'INFO',
                event=cause or 'http_request', route=route,
                method=request.method if request.method in {'GET','POST','PUT','PATCH','DELETE','HEAD','OPTIONS'} else 'OTHER',
                result=status, request_id=g.request_id, duration_ms=round(elapsed * 1000, 2)
            )), flush=True)
        return response

    @app.get('/metrics')
    def metrics():
        try:
            db().execute('SELECT 1 FROM books LIMIT 1')
            count = db().execute('SELECT COUNT(*) FROM loans WHERE returned_at IS NULL').fetchone()[0]
        except db_errors:
            g.failure = 'database_unavailable'
            ready.set(0)
            active.set(float('nan'))
        else:
            ready.set(1)
            active.set(count)
        return Response(generate_latest(registry), content_type=CONTENT_TYPE_LATEST)

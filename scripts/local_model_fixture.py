"""Opt-in, isolated simulator fixture. It never connects to a running model."""
import base64
import contextlib
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import itertools
import json
import socket
import sys
import threading
import time


class ExclusiveLoopback(ThreadingHTTPServer):
    allow_reuse_address = False
    allow_reuse_port = False
    # Wait for bounded local calls even if Go has already fallen back.
    # Otherwise a slow embedding may be omitted from the recorded cost.
    daemon_threads = False
    block_on_close = True

    def get_request(self):
        sock, peer = super().get_request()
        sock.settimeout(15)
        return sock, peer

    def server_bind(self):
        if hasattr(socket, 'SO_EXCLUSIVEADDRUSE'):
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()

    def handle_error(self, request, client_address):
        # A disconnected stream must not print its body, headers, or credentials.
        pass


def _exclusive_server(handler):
    # Darwin may keep a recently closed fixture in TIME_WAIT for about a
    # minute. Retry the bind, never a connect or SO_REUSEPORT. The host must
    # stay stopped until the fixture has the port exclusively.
    deadline = time.monotonic() + (65 if sys.platform == 'darwin' else 0)
    while True:
        try:
            return ExclusiveLoopback(('127.0.0.1', 11434), handler)
        except OSError as exc:
            remaining = deadline - time.monotonic()
            if exc.errno != errno.EADDRINUSE or remaining <= 0:
                raise RuntimeError('Local model fixture needs an unused loopback port 11434. No existing daemon was contacted.') from None
            time.sleep(min(1, remaining))


@contextlib.contextmanager
def local_bridge(respond):
    """Acquire the exclusive port before launching the test host."""
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            try:
                if (self.path != '/api/tags' or self.headers.get('Content-Length', '0') != '0'
                        or any(k in self.headers for k in ('Authorization', 'Proxy-Authorization', 'Cookie',
                                                           'x-api-key', 'x-goog-api-key', 'Transfer-Encoding'))):
                    raise ValueError('unexpected request')
                payload, = respond(self.path, {})
            except Exception:
                self.send_error(400)
                return
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(payload).encode('utf-8'))

        def do_POST(self):
            try:
                self.connection.settimeout(15)
                n = int(self.headers.get('Content-Length', '0'))
                forbidden = ('Authorization', 'Proxy-Authorization', 'x-api-key', 'x-goog-api-key',
                             'Cookie', 'Transfer-Encoding')
                if any(k in self.headers for k in forbidden) or not 0 < n <= 1200000:
                    raise ValueError('unexpected header')
                request = json.loads(self.rfile.read(n))
                if not isinstance(request, dict):
                    raise ValueError('expected object')
                chunks = iter(respond(self.path, request))
                first = next(chunks)
            except Exception:
                self.send_error(400)
                return
            self.send_response(200)
            self.send_header('Content-Type', 'application/x-ndjson' if self.path == '/api/chat' else 'application/json')
            self.end_headers()
            for obj in itertools.chain((first,), chunks):
                self.wfile.write(json.dumps(obj, ensure_ascii=False).encode('utf-8') + b'\n')
                self.wfile.flush()

    with _exclusive_server(Handler) as server:
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
        thread.start()
        try:
            yield
        finally:
            server.shutdown()
            thread.join(timeout=2)


class SimulatorModels:
    expected_rankings = 1
    expected_index_calls = (1, 3)

    def __init__(self, *, simulate_cold_start=False):
        self.images = self.rankings = self.answers = 0
        self.index_batches = self.index_queries = self.index_answers = 0
        self.selected_answers = 0
        self.simulate_cold_start = simulate_cold_start
        self.interrupt_images = 0

    def respond(self, path, body):
        if path == '/api/tags' and body == {}:
            yield {'models': [{'name': 'pa-rank:1', 'digest': '9'*64}]}
            return
        model = body.get('model')
        if model not in ('pa-eye:1', 'pa-rank:1'):
            raise ValueError('unknown model')
        if path == '/api/show' and set(body) == {'model'}:
            yield {'model_info': {'general.architecture': 'test'},
                   'capabilities': ['embedding'] if model == 'pa-rank:1' else ['completion', 'vision']}
            return
        if path == '/api/embed' and model == 'pa-rank:1':
            inputs = body.get('input')
            items = ['茶园 ' + s for s in ('最早去南门', '备用去西门', '有红茶', '可以散步', '可以停车', '午后休息')]
            if body.get('truncate') is False and inputs in (['清晨从哪里进'], ['茶园备用从哪里进']):
                self.index_queries += 1
                yield {'model': model, 'embeddings': [[1, 0]]}
                return
            if (body.get('truncate') is False and isinstance(inputs, list)
                    and len(inputs) == len(items) and sorted(inputs) == sorted(items)):
                self.index_batches += 1
                yield {'model': model, 'embeddings': [[1, 0] if x == items[0] else [0, 1] for x in inputs]}
                return
            if (not isinstance(inputs, list) or len(inputs) != 7 or not inputs[0].endswith('Query: 茶园')
                    or body.get('truncate') is not False or any(not s.startswith('茶园 ') for s in inputs[1:])):
                raise ValueError('unscoped ranking')
            self.rankings += 1
            yield {'model': model, 'embeddings': [[1, 0]] + [
                [1, 0] if '最早' in s else [0.8, 0.6] if '备用' in s else [0, 1] for s in inputs[1:]]}
            return
        if path != '/api/chat' or model != 'pa-eye:1' or body.get('stream') is not True:
            raise ValueError('unexpected route')
        messages = body['messages']
        if len(messages) not in (1,2) or len(messages) == 2 and (
                messages[0].get('role') != 'system' or 'images' in messages[0]):
            raise ValueError('unexpected system prompt')
        message = messages[-1]
        prompt = message['content']
        if message.get('role') != 'user':
            raise ValueError('unexpected role')
        if 'images' in message:
            data, = message['images']
            image = base64.b64decode(data, validate=True)
            if (not image.startswith(b'\xff\xd8') or not image.endswith(b'\xff\xd9') or len(image) > 768*1024
                    or prompt not in ('合成图片描述', '合成图片打断')):
                raise ValueError('unexpected photo input')
            self.images += 1
            if prompt.endswith('打断'):
                self.interrupt_images += 1
                if self.simulate_cold_start:
                    time.sleep(8)
            yield {'message': {'role': 'assistant', 'content': '测试图'}, 'done': False}
            time.sleep(1.5 if prompt.endswith('打断') else 0.08)
            text = '，已收到。'
        elif prompt.endswith('\n茶园备用从哪里进'):
            # The user explicitly chose the second result, not the nearest
            # vector. Only that one excerpt may reach the answer provider.
            if '["茶园 备用去西门"]' not in prompt or prompt.count('茶园') != 2 or '南门' in prompt:
                raise ValueError('unapproved memory reached generation')
            self.selected_answers += 1
            text = '备用入口在西门'
        elif prompt.endswith('\n清晨从哪里进'):
            if '["茶园 最早去南门"]' not in prompt or prompt.count('茶园') != 1:
                raise ValueError('unexpected indexed context')
            self.index_answers += 1
            text = '最早从南门入园'
        else:
            if '\n茶园\n' not in prompt or '最早去南门' not in prompt or '备用去西门' not in prompt or '午后' in prompt:
                raise ValueError('wrong context')
            self.answers += 1
            text = '南门或西门'
        yield {'message': {'role': 'assistant', 'content': text}, 'done': True}

    def verified_counts(self):
        if (self.images, self.interrupt_images, self.rankings, self.answers) != (2, 1, self.expected_rankings, 1):
            raise ValueError('unexpected simulator model request counts')
        if (self.index_batches, self.index_queries) != self.expected_index_calls or (
                self.index_answers, self.selected_answers) != (1, 1):
            raise ValueError('unexpected simulator index request counts')
        return {'imageUploads': self.images, 'embeddingBatches': self.rankings, 'memoryAnswers': self.answers,
                'indexBatches': self.index_batches, 'indexQueries': self.index_queries, 'indexAnswers': self.index_answers,
                'selectedAnswers': self.selected_answers}

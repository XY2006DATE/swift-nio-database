#!/bin/bash
set -euo pipefail
# Optionally set CLICKHOUSE_BINARY to exercise the real server in a disposable
# loopback fixture. No existing ClickHouse instance or user data is accessed.
cd "$(dirname "$0")/.."
exec python3 - <<'PYTHON'
import base64, http.server, os, pathlib, secrets, shutil, socket, ssl, subprocess, tempfile, threading, time, urllib.parse

password = secrets.token_hex(16)

class Fixture(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    redirected = False

    def log_message(self, *args):
        pass

    def reply(self, body=b'', status=200, code=None, location=None):
        self.send_response(status)
        self.send_header('Content-Length', str(len(body)))
        if code:
            self.send_header('X-ClickHouse-Exception-Code', code)
        if location:
            self.send_header('Location', location)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        target = urllib.parse.urlparse(self.path)
        params = urllib.parse.parse_qs(target.query)
        body = self.rfile.read(int(self.headers['Content-Length']))
        if target.path != '/':
            Fixture.redirected = True
            return self.reply(status=404)
        auth = 'Basic ' + base64.b64encode(f'test:{password}'.encode()).decode()
        assert self.headers['Authorization'] == auth
        assert self.headers['X-ClickHouse-Format'] == 'TabSeparatedWithNamesAndTypes'
        assert password not in self.path and 'session_id' in params
        if body == b'SELECT 1 AS connected':
            return self.reply(b'connected\nUInt8\n1\n')
        assert params.get('session_check') == ['1']
        if body == b'SELECT 42 AS answer':
            return self.reply(b'answer\nUInt8\n42\n')
        if body == b'SELECT unknownColumn':
            return self.reply(b'Code: 47. DB::Exception: Unknown identifier unknownColumn\n', 404, '47')
        if body == b'REDIRECT':
            return self.reply(status=307, location='/redirected')
        if body == b'EXPIRED':
            return self.reply(status=500, code='372')
        if body == b'SELECT number FROM numbers(4)':
            self.send_response(200)
            self.send_header('Transfer-Encoding', 'chunked')
            self.end_headers()
            # Split both the TSV schema and the last retained row across chunks.
            try:
                for part in [b'num', b'ber\nUI', b'nt64\n0\n1', b'\n2\n3\n']:
                    self.wfile.write(b'%X\r\n' % len(part) + part + b'\r\n')
                self.wfile.write(b'0\r\n\r\n')
            except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
                pass  # A bounded client may close the stream as soon as it sees the extra row.
            return
        if body == b'SELECT sleep(8)':
            # Signal the test only once a query is in flight. Wait for cancellation.
            (work / 'slow-started').touch()
            self.connection.settimeout(8)
            try:
                self.connection.recv(1)
            except OSError:
                pass
            self.close_connection = True
            return
        self.reply(status=400)

with tempfile.TemporaryDirectory(prefix='ec-clickhouse-') as temp:
    work = pathlib.Path(temp)
    (work / 'cert.cnf').write_text("""[req]
distinguished_name=dn
prompt=no
x509_extensions=ca
[dn]
CN=EC ClickHouse Test CA
[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
[dns]
subjectAltName=DNS:localhost
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
[ip]
subjectAltName=IP:127.0.0.1
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
""")
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, check=True, stderr=subprocess.PIPE)

    for name in ['ca', 'unrelated']:
        openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-sha256',
                '-config', 'cert.cnf', '-subj', f'/CN=EC Test {name}',
                '-keyout', name + '.key', '-out', name + '.pem')
        openssl('x509', '-in', name + '.pem', '-outform', 'DER', '-out', name + '.der')

    def fixture(kind):
        openssl('req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=EC HTTPS fixture',
                '-keyout', kind + '.key', '-out', kind + '.csr')
        openssl('x509', '-req', '-in', kind + '.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key',
                '-CAcreateserial', '-days', '1', '-extfile', 'cert.cnf', '-extensions', kind,
                '-out', kind + '.pem')
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(work / (kind + '.pem'), work / (kind + '.key'))
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        return server

    env = {k: v for k, v in os.environ.items() if not k.startswith('CLICKHOUSE_TEST_')}
    env['CLICKHOUSE_TEST_PASSWORD'] = password
    with fixture('dns') as dns, fixture('ip') as ip, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as plain:
        threading.Thread(target=plain.serve_forever, daemon=True).start()
        try:
            subprocess.run(['swift', 'test', '--filter', 'ClickHouseTests/testTransport'],
                           env={**env, 'CLICKHOUSE_TEST_TLS_PORT': str(dns.server_port),
                                'CLICKHOUSE_TEST_HTTP_PORT': str(plain.server_port),
                                'CLICKHOUSE_TEST_IP_PORT': str(ip.server_port),
                                'CLICKHOUSE_TEST_CA': str(work / 'ca.der'),
                                'CLICKHOUSE_TEST_WRONG_CA': str(work / 'unrelated.der'),
                                'CLICKHOUSE_TEST_STARTED': str(work / 'slow-started')}, check=True)
        finally:
            dns.shutdown()
            ip.shutdown()
            plain.shutdown()
        assert not Fixture.redirected

    binary = os.getenv('CLICKHOUSE_BINARY') or shutil.which('clickhouse')
    if not binary:
        print('Set CLICKHOUSE_BINARY for the optional live ClickHouse test')
        raise SystemExit(0)

    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        port = probe.getsockname()[1]
    (work / 'config.xml').write_text(f"""<clickhouse>
    <listen_host>127.0.0.1</listen_host><http_port>{port}</http_port>
    <path>./data/</path><tmp_path>./tmp/</tmp_path>
    <logger><level>warning</level><console>true</console></logger>
    <profiles><default/></profiles><quotas><default/></quotas>
    <users>
        <default><password/><networks><ip>127.0.0.1</ip></networks><profile>default</profile><quota>default</quota></default>
        <test><password>{password}</password><networks><ip>127.0.0.1</ip></networks><profile>default</profile><quota>default</quota></test>
    </users></clickhouse>""")
    with (work / 'log').open('w') as log:
        proc = subprocess.Popen([pathlib.Path(binary).resolve(), 'server', '--config-file=config.xml'], cwd=work,
                                env={**env, 'CLICKHOUSE_WATCHDOG_ENABLE': '0'}, stdout=log, stderr=log)
        try:
            for _ in range(150):
                if proc.poll() is not None:
                    raise RuntimeError((work / 'log').read_text()[-1000:])
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=0.2):
                        break
                except OSError:
                    time.sleep(0.1)
            subprocess.run(['swift', 'test', '--filter', 'ClickHouseTests/testServer'],
                           env={**env, 'CLICKHOUSE_TEST_PORT': str(port)}, check=True)
        finally:
            proc.terminate()
            proc.wait(timeout=20)
PYTHON

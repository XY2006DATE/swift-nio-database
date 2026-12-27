#!/bin/bash
set -euo pipefail
# Optionally set CLICKHOUSE_BINARY to exercise the real server in a disposable
# loopback fixture. No existing ClickHouse instance or user data is accessed.
cd "$(dirname "$0")/.."
exec python3 - <<'PYTHON'
import base64, http.server, os, pathlib, secrets, shutil, socket, ssl, subprocess, tempfile, threading, time, urllib.parse

password = secrets.token_hex(16)

class Fixture(http.server.BaseHTTPRequestHandler):
    redirected = False

    def log_message(self, *args):
        pass

    def do_POST(self):
        target = urllib.parse.urlparse(self.path)
        params = urllib.parse.parse_qs(target.query)
        body = self.rfile.read(int(self.headers['Content-Length']))
        auth = 'Basic ' + base64.b64encode(f'test:{password}'.encode()).decode()
        assert self.headers['Authorization'] == auth
        assert self.headers['X-ClickHouse-Format'] == 'TabSeparatedWithNamesAndTypes'
        assert password not in self.path
        if target.path != '/':
            Fixture.redirected = True
        elif body == b'REDIRECT':
            self.send_response(307)
            self.send_header('Location', '/redirected')
            self.end_headers()
            return
        elif body == b'EXPIRED':
            self.send_response(500)
            self.send_header('X-ClickHouse-Exception-Code', '372')
            self.end_headers()
            return
        else:
            assert body == b'SELECT 1 AS connected' and 'session_id' in params
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'connected\nUInt8\n1\n')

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
[extensions]
subjectAltName=DNS:localhost
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
""")
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-sha256',
                    '-config', 'cert.cnf', '-keyout', 'root.pem', '-out', 'ca.pem'],
                   cwd=work, check=True, stderr=subprocess.PIPE)
    subprocess.run(['openssl', 'req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=localhost',
                    '-keyout', 'key.pem', '-out', 'request.csr'], cwd=work, check=True, stderr=subprocess.PIPE)
    subprocess.run(['openssl', 'x509', '-req', '-in', 'request.csr', '-CA', 'ca.pem', '-CAkey', 'root.pem',
                    '-CAcreateserial', '-days', '1', '-extfile', 'cert.cnf', '-extensions', 'extensions',
                    '-out', 'cert.pem'], cwd=work, check=True, stderr=subprocess.PIPE)
    subprocess.run(['openssl', 'x509', '-in', 'ca.pem', '-outform', 'DER', '-out', 'ca.der'], cwd=work, check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(work / 'cert.pem', work / 'key.pem')
    env = {k: v for k, v in os.environ.items() if not k.startswith('CLICKHOUSE_TEST_')}
    env['CLICKHOUSE_TEST_PASSWORD'] = password
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        subprocess.run(['swift', 'test', '--filter', 'ClickHouseTests/testTransport'],
                       env={**env, 'CLICKHOUSE_TEST_TLS_PORT': str(server.server_port),
                            'CLICKHOUSE_TEST_CA': str(work / 'ca.der')}, check=True)
        server.shutdown()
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

#!/bin/bash
set -euo pipefail
# Requires redis-server with TLS support, OpenSSL, Python 3 and Swift 6.2.
cd "$(dirname "$0")/.."
exec python3 - <<'PYTHON'
from pathlib import Path
import os, socket, subprocess, tempfile, time

with tempfile.TemporaryDirectory(prefix="ec-redis-test-") as temp:
    work = Path(temp)
    def openssl(*args):
        subprocess.run(["openssl", *args], check=True, cwd=work, stderr=subprocess.DEVNULL)

    (work / "extensions.cnf").write_text("""basicConstraints=critical,CA:FALSE
subjectAltName=DNS:localhost
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
""")
    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=RedisTestCA",
            "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", "ca.key", "-out", "ca.crt")
    openssl("x509", "-in", "ca.crt", "-outform", "DER", "-out", "ca.der")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
            "-keyout", "server.key", "-out", "server.csr")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.crt", "-CAkey", "ca.key", "-CAcreateserial",
            "-extfile", "extensions.cnf", "-days", "1", "-out", "server.crt")
    with socket.socket() as plain, socket.socket() as tls:
        plain.bind(("127.0.0.1", 0))
        tls.bind(("127.0.0.1", 0))
        port, secure = plain.getsockname()[1], tls.getsockname()[1]
    server = subprocess.Popen(["redis-server", "--bind", "127.0.0.1", "--port", str(port), "--save", "",
                               "--appendonly", "no", "--tls-port", str(secure), "--tls-cert-file", "server.crt",
                               "--tls-key-file", "server.key", "--tls-ca-cert-file", "ca.crt",
                               "--tls-auth-clients", "no", "--logfile", "redis.log"], cwd=work)
    try:
        # Verify that our disposable child owns the ports before changing its ACL.
        log = work / "redis.log"
        for _ in range(100):
            if server.poll() is not None:
                raise Exception(log.read_text() if log.exists() else "Temporary TLS Redis server failed to start")
            if log.exists() and "Ready to accept connections" in log.read_text():
                break
            time.sleep(.05)
        else:
            raise Exception("Temporary Redis server timed out")
        env = dict(os.environ, REDIS_FIXTURE_PID=str(server.pid),
                   REDIS_FIXTURE_PORT=str(port), REDIS_FIXTURE_TLS_PORT=str(secure),
                   REDIS_FIXTURE_CA_DER=str(work / "ca.der"))
        subprocess.run(["swift", "test", "--filter", "RedisTests"], env=env, check=True)
    finally:
        server.terminate()
        server.wait(timeout=5)
PYTHON

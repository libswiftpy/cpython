import Foundation
import Testing
@testable import Python

// Every optional module stage.sh stages imports, and the C ones work.
@MainActor @Suite(.serialized) struct StagedStdlibTests {
    @Test func everythingImports() throws {
        try PyRuntime.initialize()
        try PyRuntime.run("""
        import sys, importlib
        names = '''string timeit statistics decimal pprint difflib shutil glob fnmatch tempfile calendar
        gettext locale base64 struct csv pickle tarfile gzip plistlib configparser ipaddress mimetypes shlex
        graphlib colorsys hashlib hmac secrets uuid argparse threading queue urllib.parse html
        html.parser tomllib zoneinfo zipfile sqlite3 xml.etree.ElementTree xml.dom.minidom unittest logging
        concurrent.futures array cmath unicodedata pyexpat binascii http.client http.server http.cookiejar
        http.cookies email email.parser email.policy email.mime.multipart quopri socketserver stringprep urllib.request platform'''.split()
        failed = []
        for n in names:
            try: importlib.import_module(n)
            except Exception as e: failed.append(f'{n}: {type(e).__name__}: {e}')
        # C modules doing real work
        import hashlib, sqlite3, struct, csv, io, base64, unicodedata, zipfile, json, decimal, statistics, timeit
        assert hashlib.md5(b'x').hexdigest() == '9dd4e461268c8034f5c8564e155c67a6'
        assert hashlib.sha1(b'x').hexdigest().startswith('11f6ad8')
        assert hashlib.sha3_256(b'x').hexdigest().startswith('741efa3')
        assert hashlib.blake2b(b'x').hexdigest()
        con = sqlite3.connect(':memory:'); con.execute('create table t(a)'); con.execute('insert into t values (42)')
        assert con.execute('select a from t').fetchone() == (42,)
        assert struct.pack('<I', 1) == b'\\x01\\x00\\x00\\x00'
        assert list(csv.reader(io.StringIO('a,b\\n1,2\\n'))) == [['a','b'],['1','2']]
        assert base64.b64encode(b'hi') == b'aGk='
        assert unicodedata.name('é') == 'LATIN SMALL LETTER E WITH ACUTE'
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w', zipfile.ZIP_DEFLATED) as z: z.writestr('a.txt', 'hello')
        with zipfile.ZipFile(io.BytesIO(buf.getvalue())) as z: assert z.read('a.txt') == b'hello'
        # Console completion uses the stdlib rlcompleter; no readline in the embedded build.
        import rlcompleter
        assert not rlcompleter._readline_available
        assert rlcompleter.Completer({'sys': sys}).complete('sys.plat', 0) == 'sys.platform'
        assert rlcompleter.Completer({}).complete('', 0) == '\\t'
        import xml.etree.ElementTree as ET
        assert ET.fromstring('<a><b>1</b></a>').find('b').text == '1'
        assert 'hello'.encode('utf-16').decode('utf-16') == 'hello'
        assert 'ö'.encode('cp1252') == b'\\xf6'
        # socket's host names go through it, gethostbyaddr's every time.
        assert 'bücher.example'.encode('idna') == b'xn--bcher-kva.example'
        assert statistics.mean([1, 2, 3]) == 2 and decimal.Decimal('0.1') + decimal.Decimal('0.2') == decimal.Decimal('0.3')
        assert timeit.timeit('1+1', number=10) >= 0
        import zoneinfo; zoneinfo.ZoneInfo('Europe/Budapest')
        # Loaded from the zip as bytecode, docstrings and signatures intact.
        assert json.__spec__.origin.endswith('stdlib.zip/json/__init__.pyc'), json.__spec__.origin
        assert 'Serialize' in json.dumps.__doc__ and str(__import__('inspect').signature(json.dumps)).startswith('(obj, *,')
        assert not failed, failed
        """)
    }

    // A real socket on loopback, the server on a thread of its own: blocking
    // socket calls let go of the GIL, so the two take turns.
    @Test func fetchesFromALocalServer() throws {
        try PyRuntime.initialize()
        try PyRuntime.run("""
        import http.client, http.server, threading, urllib.request

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self._reply(f'got {self.path}'.encode())
            def do_POST(self):
                self._reply(self.rfile.read(int(self.headers['Content-Length'])).upper())
            def _reply(self, body):
                self.send_response(200)
                self.send_header('Content-Type', 'text/plain; charset=utf-8')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            def log_message(self, *args): pass

        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05})
        thread.start()
        try:
            url = f'http://127.0.0.1:{server.server_port}'
            # No proxy: one set on the Mac would get the loopback request.
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            with opener.open(f'{url}/hello?x=1', timeout=10) as response:
                assert response.status == 200
                assert response.headers.get_content_charset() == 'utf-8'
                assert response.read() == b'got /hello?x=1'

            connection = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=10)
            connection.request('POST', '/echo', body=b'shout')
            response = connection.getresponse()
            assert (response.status, response.read()) == (200, b'SHOUT')
            connection.close()

            assert isinstance(urllib.request.getproxies(), dict)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(10)
        assert not thread.is_alive()
        """)
    }

    @Test func parsesAndWritesEmail() throws {
        try PyRuntime.initialize()
        try PyRuntime.run("""
        import email, email.policy
        from email.message import EmailMessage
        message = EmailMessage()
        message['Subject'] = 'Grüße'
        message['To'] = 'Ada <ada@example.com>'
        message.set_content('héllo wörld\\n', cte='quoted-printable')
        parsed = email.message_from_bytes(message.as_bytes(), policy=email.policy.default)
        assert parsed['Subject'] == 'Grüße'
        assert parsed['To'].addresses[0].username == 'ada'
        assert parsed['Content-Transfer-Encoding'] == 'quoted-printable'
        assert parsed.get_content() == 'héllo wörld\\n'
        """)
    }

    /// Fails where Lib or modules.txt changed, or CPython's bytecode did, with
    /// no Swift/stage.sh after it.
    @Test func zipIsCurrent() throws {
        try PyRuntime.initialize()
        let root = URL(filePath: #filePath).appending(path: "../../../..").standardizedFileURL.path
        try PyRuntime.run("""
        import importlib.util, os, sys, zipfile
        root = \(String(reflecting: root))
        names = []
        with open(f'{root}/Swift/Sources/stdlib/modules.txt') as file:
            for line in file: names += line.split('#')[0].split()
        with zipfile.ZipFile(next(p for p in sys.path if p.endswith('stdlib.zip'))) as archive:
            pyc = {entry.removesuffix('.pyc'): archive.read(entry) for entry in archive.namelist()}
        missing = [n for n in names if not n.startswith('-') and n not in pyc and f'{n}/__init__' not in pyc]
        pruned = [n for n in names if n.startswith('-')
                  and n[1:].removesuffix('.py') in pyc]
        stale = []
        for module, data in pyc.items():
            with open(f'{root}/Lib/{module}.py', 'rb') as file: source = file.read()
            if data[:4] != importlib.util.MAGIC_NUMBER or data[8:16] != importlib.util.source_hash(source):
                stale.append(module)
        assert not (missing or pruned or stale), f'run Swift/stage.sh: {missing=} {pruned=} {stale=}'
        for package, folder in (('encodings', 'encodings/encodings'), ('', '_apple_support')):
            staged = f'{root}/Swift/Sources/{folder}'
            for name in os.listdir(staged):
                if not name.endswith('.py'): continue
                with open(f'{staged}/{name}') as a, open(os.path.join(root, 'Lib', package, name)) as b:
                    assert a.read() == b.read(), f'run Swift/stage.sh: {name}'
        """)
    }
}

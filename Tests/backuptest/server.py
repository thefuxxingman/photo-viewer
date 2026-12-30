"""시험용 FTP 서버: 2121 = 일반, 2122 = FTPS(명시적 TLS). 둘 다 다른 폴더를 쓴다"""
import sys, os, threading
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import ThreadedFTPServer

def make(handler, port, root):
    os.makedirs(root, exist_ok=True)
    a = DummyAuthorizer()
    a.add_anonymous(root, perm="elradfmwMT")
    h = type("H%d" % port, (handler,), {})
    h.authorizer = a
    h.passive_ports = range(50000 + (port - 2121) * 200, 50190 + (port - 2121) * 200)
    if handler is TLS_FTPHandler:
        h.certfile = sys.argv[2]
        h.tls_control_required = h.tls_data_required = True
    return ThreadedFTPServer(("127.0.0.1", port), h)

s = [make(FTPHandler, 2121, sys.argv[1] + "/plain"), make(TLS_FTPHandler, 2122, sys.argv[1] + "/tls")]
t = threading.Thread(target=s[1].serve_forever, daemon=True); t.start()
s[0].serve_forever()

# DSH mobile gateway
#
#   浏览器 / App  ──►  本代理 127.0.0.1:4020  ──►  DSH web host 127.0.0.1:4010
#
# 为什么要有这层：
#   1. DSH web 有 Host / Origin / Sec-Fetch-Site 防跨站检查；从 App 或 Funnel 进来
#      对不上，就被拒成 403。这里统一改 Host、删掉 Origin 和 Sec-Fetch-Site。
#   2. DSH 的登录 cookie 是 SameSite=Strict。从 App 跳到网页是跨站，
#      浏览器不会带上它。这里改成 SameSite=None; Secure（外网）
#      或 SameSite=Lax（家里 http）。
#   3. 固定入口 /go：读出 login-url.txt 里当前有效的登录地址再 302。
#      换 token 不用重新打包 App。
#   4. /sidu.apk：把 dist/sidu.apk 直接发给手机。
#
# 环境变量（都有默认值，按需设置）：
#   DSH_PUBLIC_HOST        Funnel 的域名，例如 desktop-xxxx.tailxxxx.ts.net
#   DSH_PROXY_PORT         代理端口，默认 4020
#   DSH_HOST_PORT          DSH Host 端口，默认 4010
#   DSH_ENTRY_FILE         登录地址文件，默认 ./login-url.txt
#   DSH_APK_PATH           要分发的 APK，默认 ../dist/sidu.apk
#
# 用 Python 3 运行：python dsh-gateway-proxy.py

import os
import re
import socket
import threading
from pathlib import Path

HERE = Path(__file__).resolve().parent
APK_PATH = Path(os.environ.get("DSH_APK_PATH", str(HERE.parent / "dist" / "sidu.apk")))
ENTRY_PATH = Path(os.environ.get("DSH_ENTRY_FILE", str(HERE / "login-url.txt")))

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = int(os.environ.get("DSH_PROXY_PORT", "4020"))
UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = int(os.environ.get("DSH_HOST_PORT", "4010"))
FORCE_HOST = os.environ.get("DSH_PUBLIC_HOST", "localhost").encode()


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def read_head(conn):
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = conn.recv(8192)
        if not chunk:
            return None, buf
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    return head, rest


def is_lan_host(value):
    """判断一个 Host 头是不是局域网地址（用来决定走 http + Lax 还是 https + None）。"""
    return value.startswith(b"192.168.") or value.startswith(b"10.") or value.startswith(b"172.")


def handle(conn):
    try:
        head, rest = read_head(conn)
        if head is None:
            conn.close()
            return
        lines = head.split(b"\r\n")
        request_line = lines[0]

        if request_line.startswith(b"GET /sidu.apk"):
            try:
                data = APK_PATH.read_bytes()
                header = (
                    "HTTP/1.1 200 OK\r\n"
                    "Content-Type: application/vnd.android.package-archive\r\n"
                    "Content-Length: " + str(len(data)) + "\r\n"
                    "Content-Disposition: attachment; filename=\"sidu.apk\"\r\n"
                    "Connection: close\r\n\r\n"
                ).encode()
                conn.sendall(header + data)
                print("GET /sidu.apk -> 200 " + str(len(data)) + " bytes", flush=True)
            except OSError:
                conn.sendall(b"HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n")
            conn.close()
            return

        if request_line.startswith(b"GET /go"):
            try:
                target = ENTRY_PATH.read_text(encoding="utf-8-sig").strip()
                host_line = b"-"
                for hl in lines[1:]:
                    if hl.lower().startswith(b"host:"):
                        host_line = hl.split(b":", 1)[1].strip()
                        break
                if is_lan_host(host_line):
                    # 在家用局域网时把入口也换成局域网地址
                    target = "http://" + host_line.decode("latin1") + "/?" + target.split("?", 1)[1]
                response = (
                    "HTTP/1.1 302 Found\r\n"
                    "Location: " + target + "\r\n"
                    "Cache-Control: no-store\r\n"
                    "Content-Length: 0\r\n"
                    "Connection: close\r\n\r\n"
                ).encode()
                conn.sendall(response)
                print("GET /go -> 302 " + target, flush=True)
            except OSError:
                conn.sendall(b"HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\n\r\n")
            conn.close()
            return

        headers = []
        is_upgrade = False
        info = {"cookie": b"no", "site": b"-", "ua": b"-", "host": b"-"}
        for line in lines[1:]:
            low = line.lower()
            name = low.split(b":", 1)[0].strip()
            if name == b"host":
                info["host"] = low.split(b":", 1)[1].strip()[:64]
            if name == b"cookie":
                info["cookie"] = b"yes"
            if name == b"sec-fetch-site":
                info["site"] = low.split(b":", 1)[1].strip()
            if name == b"user-agent":
                info["ua"] = line.split(b":", 1)[1].strip()[:60]
            if name in (b"sec-fetch-site", b"origin"):
                continue
            if name == b"host":
                headers.append(b"Host: " + FORCE_HOST)
                continue
            if name == b"upgrade":
                is_upgrade = True
            headers.append(line)
        if not is_upgrade:
            headers = [h for h in headers if not h.lower().startswith(b"connection:")]
            headers.append(b"Connection: close")

        payload = request_line + b"\r\n" + b"\r\n".join(headers) + b"\r\n\r\n" + rest
        upstream = socket.create_connection((UPSTREAM_HOST, UPSTREAM_PORT), timeout=10)
        upstream.settimeout(None)
        print(
            request_line.decode("latin1"),
            "cookie=" + info["cookie"].decode("latin1"),
            "site=" + info["site"].decode("latin1"),
            "upgrade=" + ("yes" if is_upgrade else "no"),
            "host=" + info["host"].decode("latin1"),
            "ua=" + info["ua"].decode("latin1"),
            flush=True,
        )
        upstream.sendall(payload)
        # 请求体可能还在后面几包里：先开始把客户端发来的剩余数据转给后端，
        # 再等后端响应。否则大一点的 POST 会被切成两半、后端一直等到超时。
        threading.Thread(target=pipe, args=(conn, upstream), daemon=True).start()

        resp_head = b""
        while b"\r\n\r\n" not in resp_head:
            chunk = upstream.recv(16384)
            if not chunk:
                break
            resp_head += chunk
            if len(resp_head) > 65536:
                break

        header_part, sep, body_part = resp_head.partition(b"\r\n\r\n")
        if is_lan_host(info["host"]):
            # 局域网是 http，不能带 Secure；Lax 在顶层跳转时也会带上
            header_part = re.sub(rb"(?i)samesite=strict", b"SameSite=Lax", header_part)
        else:
            header_part = re.sub(rb"(?i)samesite=strict", b"SameSite=None; Secure", header_part)
        resp_head = header_part + sep + body_part

        status_line = resp_head.split(b"\r\n", 1)[0].decode("latin1", "replace")
        print("  -> " + status_line + " bytes=" + str(len(resp_head)), flush=True)
        if resp_head:
            conn.sendall(resp_head)
        pipe(upstream, conn)
        try:
            upstream.close()
        except OSError:
            pass
        try:
            conn.close()
        except OSError:
            pass
    except OSError:
        try:
            conn.close()
        except OSError:
            pass


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((LISTEN_HOST, LISTEN_PORT))
    server.listen(128)
    print(f"gateway {LISTEN_HOST}:{LISTEN_PORT} -> {UPSTREAM_HOST}:{UPSTREAM_PORT}", flush=True)
    while True:
        conn, _ = server.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()

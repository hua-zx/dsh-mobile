# 局域网转发：手机连同一个 Wi-Fi 时直接用这个，不绕 Funnel。
#
#   手机 → http://<电脑局域网IP>:4010 → 127.0.0.1:4020（网关代理）→ DSH Host
#
# 为什么转给 4020 而不是直接给 4010：4010 的 DSH Host 需要网关帮它改
# Sec-Fetch-Site / SameSite。端口没有变（外面听 4010），所以 App 的
# LAN_URL 只需要填 http://<电脑IP>:4010/go。
#
# 运行：python lan-forward.py

import os
import socket
import threading

LISTEN_HOST = os.environ.get("DSH_LAN_LISTEN", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("DSH_LAN_PORT", "4010"))
TARGET_HOST = "127.0.0.1"
TARGET_PORT = int(os.environ.get("DSH_PROXY_PORT", "4020"))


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


def handle(client):
    try:
        upstream = socket.create_connection((TARGET_HOST, TARGET_PORT), timeout=10)
        upstream.settimeout(None)
    except OSError:
        try:
            client.close()
        except OSError:
            pass
        return
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, client), daemon=True).start()


def main():
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((LISTEN_HOST, LISTEN_PORT))
    server.listen(64)
    print(f"forwarding {LISTEN_HOST}:{LISTEN_PORT} -> {TARGET_HOST}:{TARGET_PORT}", flush=True)
    while True:
        client, _ = server.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()

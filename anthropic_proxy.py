#!/usr/bin/env python3
"""
Anthropic API 本地代理 — 支持普通响应 & SSE 流式响应
无需安装任何第三方库，仅使用 Python 标准库。

使用方法
--------
① 本地启动代理（本机执行）:
      python3 anthropic_proxy.py [端口号]   # 默认端口 8888

② 建立 SSH 反向隧道（本机执行，将远程端口映射回本机代理）:
      ssh -R 8888:127.0.0.1:8888 user@remote-server

③ 在远程服务器上配置并启动 Claude Code（远程执行）:
      export ANTHROPIC_BASE_URL=http://localhost:8888
      claude
"""

import http.client
import ssl
import sys
import logging
from http.server import HTTPServer, BaseHTTPRequestHandler

# ── 配置 ──────────────────────────────────────────────────────────────────────
TARGET_HOST  = "api.anthropic.com"
DEFAULT_PORT = 8888
CHUNK_SIZE   = 4096      # SSE 流每次读取的字节数
TIMEOUT      = 300       # 上游连接超时（秒），流式请求可能很长

# ── 日志 ──────────────────────────────────────────────────────────────────────
logging.basicConfig(
    format="%(asctime)s  %(message)s",
    datefmt="%H:%M:%S",
    level=logging.INFO,
)
log = logging.getLogger(__name__)

# RFC 2616 Hop-by-hop 头，不应被代理转发
HOP_BY_HOP = frozenset({
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade",
})


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"   # 必须是 1.1 才能使用 chunked 编码

    def do_GET(self):  self._forward()
    def do_POST(self): self._forward()

    # ── 核心转发逻辑 ──────────────────────────────────────────────────────────
    def _forward(self):
        # 1. 读取请求体
        content_length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(content_length) if content_length else None

        # 2. 整理请求头（去掉 hop-by-hop 及由代理自己管理的头）
        req_headers = {
            k: v for k, v in self.headers.items()
            if k.lower() not in HOP_BY_HOP | {"host", "content-length"}
        }
        req_headers["Host"] = TARGET_HOST
        if body:
            req_headers["Content-Length"] = str(len(body))

        log.info(f"→ {self.command} {self.path}")

        # 3. 连接 Anthropic 上游
        ctx = ssl.create_default_context()
        try:
            conn = http.client.HTTPSConnection(TARGET_HOST, context=ctx, timeout=TIMEOUT)
            conn.request(self.command, self.path, body=body, headers=req_headers)
            upstream = conn.getresponse()
        except Exception as exc:
            log.error(f"上游连接失败: {exc}")
            self._send_error(502, str(exc))
            return

        # 4. 判断是否为 SSE 流式响应
        content_type = upstream.getheader("Content-Type") or ""
        is_stream = "text/event-stream" in content_type
        log.info(f"← {upstream.status}  {'[SSE 流]' if is_stream else '[普通响应]'}")

        # 5. 转发响应头
        self.send_response(upstream.status)
        for name, value in upstream.getheaders():
            if name.lower() not in HOP_BY_HOP | {"content-length"}:
                self.send_header(name, value)

        if is_stream:
            # SSE：使用 chunked 传输，实时逐块转发
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            self._forward_stream(upstream)
        else:
            # 普通响应：读完整体后用 Content-Length 发送
            data = upstream.read()
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)

        conn.close()

    # ── SSE 流式转发 ──────────────────────────────────────────────────────────
    def _forward_stream(self, upstream):
        """
        将上游 SSE 响应以 HTTP chunked 编码实时转发给客户端。
        每读到一块数据立即 flush，保证低延迟。
        """
        try:
            while True:
                chunk = upstream.read(CHUNK_SIZE)
                if not chunk:
                    break
                # chunked 格式: <十六进制长度>\r\n<数据>\r\n
                self.wfile.write(f"{len(chunk):X}\r\n".encode("ascii"))
                self.wfile.write(chunk)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            # 结束标志
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass  # 客户端提前断开，正常情况

    # ── 错误响应 ──────────────────────────────────────────────────────────────
    def _send_error(self, code: int, message: str):
        body = message.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass  # 屏蔽默认访问日志，用自定义日志代替


# ── 入口 ──────────────────────────────────────────────────────────────────────
def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_PORT
    bind = "127.0.0.1"

    server = HTTPServer((bind, port), ProxyHandler)

    print()
    print("  Anthropic 本地代理")
    print(f"  {'─' * 50}")
    print(f"  监听地址 : {bind}:{port}")
    print()
    print("  步骤 ①  新开一个终端，建立 SSH 反向隧道（本机执行）:")
    print(f"          ssh -R {port}:{bind}:{port} user@remote-server")
    print()
    print("  步骤 ②  在远程服务器上执行:")
    print(f"          export ANTHROPIC_BASE_URL=http://localhost:{port}")
    print(f"          claude")
    print()
    print("  Ctrl+C 停止代理")
    print()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n代理已停止。")


if __name__ == "__main__":
    main()

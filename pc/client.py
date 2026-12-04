# -*- coding: utf-8 -*-
"""
iOSRemote PC 端 — 阶段一：实时显示越狱 iPhone 画面。

用法：
    python client.py <iPhone局域网IP> [--video-port 61001] [--ctrl-port 61000]

依赖：
    pip install -r requirements.txt

阶段二（回控）的鼠标事件已预留接口：把窗口内的鼠标操作映射回 iPhone 坐标，
通过控制通道发送 JSON；iOS 端实现触摸注入后即生效。
"""

import sys
import json
import queue
import socket
import argparse
import threading

import av
import numpy as np

from PySide6.QtWidgets import QApplication, QMainWindow, QLabel
from PySide6.QtGui import QImage, QPixmap
from PySide6.QtCore import Qt, QTimer


class ControlChannel:
    """控制通道（阶段二）：PC -> iOS 发送触摸/键盘指令。"""

    def __init__(self, host, port):
        self.host, self.port = host, port
        self.sock = None
        self.lock = threading.Lock()

    def connect(self):
        try:
            self.sock = socket.create_connection((self.host, self.port), timeout=3)
            print(f"[ctrl] 已连接 {self.host}:{self.port}")
        except OSError as e:
            # 阶段一 iOS 端控制通道可能未就绪，不阻断投屏
            print(f"[ctrl] 连接失败（阶段二才需要）: {e}")
            self.sock = None

    def send(self, obj):
        if not self.sock:
            return
        try:
            with self.lock:
                self.sock.sendall((json.dumps(obj) + "\n").encode("utf-8"))
        except OSError:
            pass


class Viewer(QMainWindow):
    def __init__(self, host, video_port, ctrl_port):
        super().__init__()
        self.setWindowTitle(f"iOSRemote — {host}")
        self.label = QLabel("连接中…")
        self.label.setAlignment(Qt.AlignCenter)
        self.label.setStyleSheet("background:#111;color:#ddd;")
        self.setCentralWidget(self.label)
        self.resize(390, 844)

        self.frames = queue.Queue(maxsize=2)   # 只保留最新帧，降低延迟
        self.frame_w = self.frame_h = 0
        self.ctrl = ControlChannel(host, ctrl_port)
        self.ctrl.connect()

        self.timer = QTimer(self)
        self.timer.timeout.connect(self.pump)
        self.timer.start(16)  # ~60Hz 刷新

        self.decoder = threading.Thread(
            target=self._decode, args=(host, video_port), daemon=True)
        self.decoder.start()

        # 鼠标事件（阶段二）
        self.label.setMouseTracking(True)
        self.label.mousePressEvent = self._on_press
        self.label.mouseMoveEvent = self._on_move
        self.label.mouseReleaseEvent = self._on_release

    # ---- 解码线程 ----
    def _decode(self, host, video_port):
        url = f"tcp://{host}:{video_port}"
        try:
            container = av.open(url, format="h264")
            print(f"[video] 已连接 {url}")
            for frame in container.decode(video=0):
                arr = frame.to_ndarray(format="bgr24")
                self.frame_w, self.frame_h = frame.width, frame.height
                if self.frames.full():
                    try:
                        self.frames.get_nowait()
                    except queue.Empty:
                        pass
                self.frames.put_nowait(arr)
        except Exception as e:
            print(f"[video] 错误: {e}")

    # ---- GUI 刷新 ----
    def pump(self):
        if self.frames.empty():
            return
        arr = self.frames.get()
        h, w, _ = arr.shape
        qimg = QImage(arr.data, w, h, arr.strides[0], QImage.Format_BGR888)
        pix = QPixmap.fromImage(qimg)
        self.label.setPixmap(self._fit(pix))

    def _fit(self, pix):
        size = self.label.size()
        return pix.scaled(size, Qt.KeepAspectRatio, Qt.SmoothTransformation)

    # ---- 坐标映射：窗口坐标 -> 视频坐标 ----
    def _map(self, pos):
        lw, lh = self.label.width(), self.label.height()
        if not self.frame_w or not self.frame_h:
            return None
        scale = min(lw / self.frame_w, lh / self.frame_h)
        dw, dh = self.frame_w * scale, self.frame_h * scale
        ox, oy = (lw - dw) / 2, (lh - dh) / 2
        x = (pos.x() - ox) / scale
        y = (pos.y() - oy) / scale
        if 0 <= x <= self.frame_w and 0 <= y <= self.frame_h:
            return int(x), int(y)
        return None

    # ---- 鼠标事件 -> 控制指令（阶段二生效） ----
    def _on_press(self, e):
        p = self._map(e.position())
        if p:
            self.ctrl.send({"t": "d", "x": p[0], "y": p[1]})

    def _on_move(self, e):
        p = self._map(e.position())
        if p:
            self.ctrl.send({"t": "m", "x": p[0], "y": p[1]})

    def _on_release(self, e):
        p = self._map(e.position())
        if p:
            self.ctrl.send({"t": "u", "x": p[0], "y": p[1]})


def main():
    ap = argparse.ArgumentParser(description="iOSRemote PC 客户端")
    ap.add_argument("host", help="iPhone 局域网 IP")
    ap.add_argument("--video-port", type=int, default=61001)
    ap.add_argument("--ctrl-port", type=int, default=61000)
    args = ap.parse_args()

    app = QApplication(sys.argv)
    win = Viewer(args.host, args.video_port, args.ctrl_port)
    win.show()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()

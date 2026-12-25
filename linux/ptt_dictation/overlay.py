"""The pill at the bottom of the screen while dictating.

It must never take keyboard focus, or the paste would land in it. An ordinary
window can't promise that on Wayland, so this uses "layer shell", the interface
panels and on-screen displays use: it is told to take no keyboard input at all
and to let clicks fall through. KWin puts it on the screen you are working on."""

import math
import mmap
import os
import tempfile
import time

from PySide6.QtCore import QObject, QPointF, QRectF, Qt, QTimer
from PySide6.QtGui import QColor, QFont, QImage, QPainter, QPainterPath, QPen
from pywayland.protocol.wayland import WlCompositor, WlShm

from .protocol.wlr_layer_shell_unstable_v1 import ZwlrLayerShellV1, ZwlrLayerSurfaceV1

WIDTH, HEIGHT, MARGIN = 240, 64, 90
BARS = 12
RED, ORANGE = QColor("#ff453a"), QColor("#ff9f0a")


class _Buffer:
    """A piece of memory shared with KWin: we draw into it, KWin shows it."""

    def __init__(self, shm, scale: int):
        self.scale = scale
        self.busy = False
        width, height = WIDTH * scale, HEIGHT * scale
        stride, size = width * 4, width * height * 4
        # A nameless file in the runtime folder, which exists only in memory.
        with tempfile.TemporaryFile(dir=os.environ.get("XDG_RUNTIME_DIR")) as file:
            file.truncate(size)
            self.memory = mmap.mmap(file.fileno(), size)
            pool = shm.create_pool(file.fileno(), size)
            self.wl = pool.create_buffer(0, width, height, stride, WlShm.format.argb8888)
            pool.destroy()
        self.wl.dispatcher["release"] = self._released

    def _released(self, _buffer):
        self.busy = False


class Overlay(QObject):
    def __init__(self, connection):
        super().__init__()
        self._connection = connection
        self._compositor = connection.bind(WlCompositor, 6)
        self._shm = connection.bind(WlShm, 1)
        self._shell = connection.bind(ZwlrLayerShellV1, 1)
        self._surface = self._layer = None
        self._configured = False
        self._scale = 1
        self._buffers: list[_Buffer] = []
        self._levels = [0.0] * BARS
        self._shown_levels = [0.0] * BARS
        self._face, self._caption = "recording", ""
        self._timer = QTimer(self, interval=33)
        self._timer.timeout.connect(self._draw)

    @property
    def available(self) -> bool:
        return None not in (self._compositor, self._shm, self._shell)

    def show_recording(self, rewrite: bool):
        if self._face == "processing" or self._surface is None:
            self._levels = [0.0] * BARS
            self._shown_levels = [0.0] * BARS
        self._face = "rewrite" if rewrite else "recording"
        self._show()

    def show_processing(self, caption: str):
        self._face, self._caption = "processing", caption
        self._show()

    def push_level(self, level: float):
        self._levels = self._levels[1:] + [level]

    def _show(self):
        if self._surface is not None or not self.available:
            return
        self._surface = self._compositor.create_surface()
        self._surface.dispatcher["preferred_buffer_scale"] = self._on_scale
        # No screen named: KWin picks the one you are working on.
        self._layer = self._shell.get_layer_surface(
            self._surface, None, ZwlrLayerShellV1.layer.overlay, "ptt-dictation")
        self._layer.dispatcher["configure"] = self._on_configure
        self._layer.dispatcher["closed"] = lambda _layer: self.hide()
        self._layer.set_size(WIDTH, HEIGHT)
        self._layer.set_anchor(ZwlrLayerSurfaceV1.anchor.bottom)
        self._layer.set_margin(0, 0, MARGIN, 0)
        self._layer.set_keyboard_interactivity(ZwlrLayerSurfaceV1.keyboard_interactivity.none)
        nothing = self._compositor.create_region()
        self._surface.set_input_region(nothing)      # clicks go to what is below
        nothing.destroy()
        self._surface.commit()
        self._connection.display.flush()
        self._timer.start()

    def hide(self):
        self._timer.stop()
        if self._surface is None:
            return
        self._layer.destroy()
        self._surface.destroy()
        self._layer = self._surface = None
        self._configured = False
        for buffer in self._buffers:
            buffer.wl.destroy()
        self._buffers = []
        self._connection.display.flush()

    def _on_scale(self, _surface, scale):
        self._scale = max(1, scale)

    def _on_configure(self, layer, serial, _width, _height):
        layer.ack_configure(serial)
        self._configured = True
        self._draw()

    def _free_buffer(self) -> _Buffer | None:
        for buffer in self._buffers:
            if not buffer.busy and buffer.scale == self._scale:
                return buffer
        if len(self._buffers) >= 6:
            return None          # KWin is behind; skip this frame
        self._buffers.append(_Buffer(self._shm, self._scale))
        return self._buffers[-1]

    def _draw(self):
        if self._surface is None or not self._configured:
            return
        buffer = self._free_buffer()
        if buffer is None:
            return
        size = (WIDTH * buffer.scale, HEIGHT * buffer.scale)
        image = QImage(*size, QImage.Format.Format_ARGB32_Premultiplied)
        image.setDevicePixelRatio(buffer.scale)
        self.paint(image)
        buffer.memory[:] = bytes(image.constBits())
        buffer.busy = True
        self._surface.set_buffer_scale(buffer.scale)
        self._surface.attach(buffer.wl, 0, 0)
        self._surface.damage_buffer(0, 0, *size)
        self._surface.commit()
        self._connection.display.flush()

    def paint(self, image: QImage):
        image.fill(Qt.GlobalColor.transparent)
        painter = QPainter(image)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor(0, 0, 0, 205))
        painter.drawRoundedRect(QRectF(0, 0, WIDTH, HEIGHT), 16, 16)
        middle = HEIGHT / 2
        if self._face == "processing":
            self._paint_wave(painter, 34, middle)
            font = QFont("Noto Sans")
            font.setPixelSize(14)
            font.setWeight(QFont.Weight.Medium)
            painter.setFont(font)
            painter.setPen(QColor(255, 255, 255, 230))
            painter.drawText(QRectF(60, 0, WIDTH - 70, HEIGHT), Qt.AlignmentFlag.AlignVCenter, self._caption)
        else:
            (self._paint_pencil if self._face == "rewrite" else self._paint_mic)(painter, 44, middle)
            painter.setPen(Qt.PenStyle.NoPen)
            painter.setBrush(QColor(255, 255, 255, 230))
            for i, level in enumerate(self._levels):
                # Move part of the way each frame, so bars glide instead of jumping.
                self._shown_levels[i] += (level - self._shown_levels[i]) * 0.5
                height = 6 + 26 * self._shown_levels[i]
                painter.drawRoundedRect(QRectF(76 + i * 11, middle - height / 2, 5, height), 2.5, 2.5)
        painter.end()

    @staticmethod
    def _paint_mic(painter, x, y):
        painter.setBrush(RED)
        painter.drawRoundedRect(QRectF(x - 4, y - 12, 8, 14), 4, 4)
        painter.setBrush(Qt.BrushStyle.NoBrush)
        painter.setPen(QPen(RED, 2, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
        painter.drawArc(QRectF(x - 8, y - 10, 16, 16), 180 * 16, 180 * 16)
        painter.drawLine(QPointF(x, y + 6), QPointF(x, y + 11))
        painter.drawLine(QPointF(x - 4, y + 11), QPointF(x + 4, y + 11))

    @staticmethod
    def _paint_pencil(painter, x, y):
        painter.save()
        painter.translate(x, y)
        painter.rotate(45)
        painter.setBrush(ORANGE)
        painter.drawRoundedRect(QRectF(-3.5, -13, 7, 4), 1.5, 1.5)
        painter.drawRect(QRectF(-3.5, -8, 7, 13))
        tip = QPainterPath(QPointF(-3.5, 6))
        tip.lineTo(3.5, 6)
        tip.lineTo(0, 13)
        tip.closeSubpath()
        painter.drawPath(tip)
        painter.restore()

    @staticmethod
    def _paint_wave(painter, x, y):
        painter.setBrush(QColor(255, 255, 255, 230))
        for i in range(5):
            height = 7 + 9 * (1 + math.sin(time.monotonic() * 7 - i * 0.9))
            painter.drawRoundedRect(QRectF(x - 12 + i * 6, y - height / 2, 3, height), 1.5, 1.5)

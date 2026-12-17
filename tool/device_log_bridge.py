#!/usr/bin/env python3
"""设备日志桥接器：把 ESP32 等串口设备的输出转成结构化 JSON 行，供 FlutterAppConsole 读取。

跨平台后端：
  - macOS / Linux：仅用标准库 termios，零依赖，支持 /dev/cu.* 任意波特率（IOSSIOSPEED）
  - Windows：使用 pyserial，串口为 COMx（需 pip install pyserial）

stdout 每行一条 JSON（平台无关）：
  状态:  {"type": "status", "running": true, "port": "...", "baud": 115200}
  日志:  {"type": "frame", "seq": 1, "time": "HH:MM:SS.mmm", "raw": "...",
          "level": "I", "tag": "main", "text": "...", "metrics": {...}}
  错误:  {"type": "error", "message": "..."}

用法：
    python3 device_log_bridge.py --list
    python3 device_log_bridge.py -p /dev/cu.wchusbserial10 -b 115200   # macOS
    python  device_log_bridge.py -p COM3 -b 115200                      # Windows

退出：父进程终止或 Ctrl+C。所有诊断写 stderr，stdout 只保留 JSON 行。
"""

from __future__ import annotations

import argparse
import binascii
import codecs
from contextlib import contextmanager
import tempfile
import signal
from collections import Counter, deque
import datetime
import hashlib
import importlib.util
from functools import lru_cache
from pathlib import Path
import glob
import json
import os
import platform
import re
import subprocess
import sys
import threading
import time

IS_WINDOWS = sys.platform == "win32"

# pyserial 只在 Windows 必需；macOS/Linux 不需要，保持零依赖。
try:
    import serial
    import serial.tools.list_ports as serial_ports

    HAS_PYSERIAL = True
except ImportError:
    serial = None
    serial_ports = None
    HAS_PYSERIAL = False

if not IS_WINDOWS:
    import fcntl
    import select
    import struct
    import termios

    IOSSIOSPEED = 0x80005402 | (struct.calcsize("L") << 16)  # macOS IOSSIOSPEED = _IOW('T', 2, speed_t)

USB_PORT_KIND = "USB 硬件串口（可用）"
NON_HARDWARE = ("Bluetooth-Incoming-Port", "debug-console")

# ESP-IDF: "I (12345) main: free ram: 109856 bytes"
IDF_LINE = re.compile(r"^([EWIVD])\s*\(\s*(\d+)\s*\)\s*([^:]+):\s*(.*)$")
# 简化格式: "main: free ram: 109856 bytes" 或 "W heap: ..."（级别前缀）
TAG_LINE = re.compile(r"^([A-Za-z0-9_.-]+):\s*(.*)$")
LEVEL_PREFIX = re.compile(r"^([EWIVD])\s+([A-Za-z0-9_.-]+):\s*(.*)$")
# 内存指标。注意 "Minimum free ram" 也含 "free ram"，需先剥离 min 再匹配 free，避免重复计数。
METRIC_PATTERNS = {
    "total_heap": re.compile(r"total internal heap:\s*(\d+)\s*bytes", re.I),
    "min_free_ram": re.compile(r"minimum free ram:\s*(\d+)\s*bytes", re.I),
    "max_block": re.compile(r"max continuous block:\s*(\d+)\s*bytes", re.I),
}
FREE_RAM = re.compile(r"free ram:\s*(\d+)\s*bytes", re.I)
MIN_FREE_RAM = re.compile(r"minimum\s+free ram:\s*(\d+)\s*bytes", re.I)
LEVEL_NAME = {
    "E": "error",
    "W": "warning",
    "I": "info",
    "D": "debug",
    "V": "verbose",
}

# ---------- USB 设备扫描（--scan）----------
USB_CLASS_NAMES = {
    0: "按接口定义",
    2: "CDC 通信设备",
    9: "USB Hub",
    0x11: "Billboard / Type-C 附件",
    0xDC: "诊断设备",
    0xE0: "无线控制器",
    0xEF: "复合设备",
    0xFF: "厂商自定义 (vendor-specific)",
}
# 常见 USB 转串口芯片：命中后给出芯片名与驱动提示
SERIAL_CHIPS = {
    (0x1A86, 0x7522): ("WCH 沁恒 CH340 串口", "需 WCH CH34xSER (dext) 驱动"),
    (0x1A86, 0x7523): ("WCH 沁恒 CH340 串口", "需 WCH CH34xSER (dext) 驱动"),
    (0x1A86, 0x5523): ("WCH 沁恒 CH341 串口", "需 WCH CH34xSER (dext) 驱动"),
    (0x1A86, 0x55D4): ("WCH 沁恒 CH9102F 串口", "需 WCH CH34xSER (dext) 驱动"),
    (0x10C4, 0xEA60): ("Silicon Labs CP210x 串口", "需 CP210x 驱动（或系统内置 CDC）"),
    (0x0403, 0x6001): ("FTDI FT232 串口", "需 FTDI VCP 驱动"),
    (0x067B, 0x2303): ("Prolific PL2303 串口", "需 Prolific 驱动"),
    (0x303A, 0x1001): ("Espressif USB-JTAG-Serial", "系统内置 CDC-ACM，免驱"),
    (0x2341, 0x0043): ("Arduino Uno (ATmega16U2)", "系统内置 CDC-ACM，免驱"),
}


_output_lock = threading.Lock()


def emit(obj: dict) -> None:
    with _output_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()


def diag(message: str) -> None:
    sys.stderr.write(message + "\n")
    sys.stderr.flush()


# 串口上电/复位瞬间常混入非文本字节：CH340 线路噪声、ESP ROM 的 SYNC 同步
# 序列（07 07 12 20）、握手残留等。这些不是可读日志。保留 \t \n \r 用于
# 排版与分行，其余 C0 控制字符和 DEL 统一剔除。
_DROP_BYTES = bytes(b for b in range(0x20) if b not in (0x09, 0x0A, 0x0D)) + b"\x7f"


def sanitize_text(data: bytes) -> str:
    """把一段串口原始字节转成干净的可读文本。

    顺序：先在字节层剔除控制字符，再用 UTF-8 容错解码，最后移除解码产生的
    U+FFFD 替换字符（原本就是无法解码的噪声字节）。结果为空说明整段是噪声，
    调用方应丢弃该行。
    """
    if not data:
        return ""
    data = re.sub(rb"\x1b\[[0-9;]*m", b"", data)
    cleaned = data.translate(None, delete=_DROP_BYTES)
    text = cleaned.decode("utf-8", errors="replace").replace("\ufffd", "")
    return text.strip()


def noise_to_hex(data: bytes) -> str:
    """把原始字节转成「噪声以十六进制显示」的可读串。

    - 可打印 ASCII（含空格）与 \t\r\n 原样保留
    - 合法 UTF-8 多字节字符（非替换符 U+FFFD）正常解码保留
    - 控制字符、DEL、非法/孤立字节显示为 [XX]，连续噪声合并为 [XX XX ...]

    与 sanitize_text 共用同一份原始字节：前者丢弃噪声，后者把噪声可视化。
    """
    if not data:
        return ""
    parts: list[str] = []
    noise = bytearray()

    def flush_noise() -> None:
        if noise:
            parts.append("[" + " ".join(f"{b:02X}" for b in noise) + "]")
            noise.clear()

    i = 0
    size = len(data)
    while i < size:
        b = data[i]
        # 可打印 ASCII 与排版字符 → 文本
        if b in (0x09, 0x0A, 0x0D) or 0x20 <= b <= 0x7E:
            flush_noise()
            parts.append(chr(b))
            i += 1
            continue
        # 尝试识别合法 UTF-8 多字节字符（首字节决定长度）
        if 0xC2 <= b <= 0xF4:
            try_len = 2 if b < 0xE0 else (3 if b < 0xF0 else 4)
            if i + try_len <= size:
                try:
                    text = data[i : i + try_len].decode("utf-8")
                except UnicodeDecodeError:
                    text = ""
                if len(text) == 1 and text != "\ufffd":
                    flush_noise()
                    parts.append(text)
                    i += try_len
                    continue
        # 其余视为噪声字节
        noise.append(b)
        i += 1

    flush_noise()
    return "".join(parts).strip()


def list_ports() -> list[str]:
    """枚举串口。macOS 用 /dev/cu.*，Windows 用 pyserial 的 COMx。"""
    if IS_WINDOWS:
        if not HAS_PYSERIAL:
            return []
        try:
            return [p.device for p in sorted(serial_ports.comports(), key=_win_port_order)]
        except Exception as exc:  # noqa: BLE001 - 枚举失败不影响主流程
            diag(f"枚举串口失败: {exc}")
            return []
    return sorted(glob.glob("/dev/cu.*"))


def hardware_ports() -> list[str]:
    if IS_WINDOWS:
        return list_ports()
    return [p for p in list_ports() if not any(k in p for k in NON_HARDWARE)]


def port_identities(infos) -> dict[str, str]:
    """同一转接器的多个串口或重复的出厂号不能共用参数。"""
    keys = {}
    for p in infos:
        sn = (p.serial_number or "").strip()
        if p.vid is None or p.pid is None or not sn or not sn.strip("0"):
            continue
        keys[p.device] = f"usb:{p.vid:04x}:{p.pid:04x}:{sn}"
    counts = Counter(keys.values())
    return {port: key for port, key in keys.items() if counts[key] == 1}


def port_inventory() -> dict:
    infos = []
    if HAS_PYSERIAL:
        try:
            infos = list(serial_ports.comports())
        except Exception as exc:
            if IS_WINDOWS:
                return {"type": "error", "message": f"枚举串口失败: {exc}"}
            diag(f"无法读取 USB 序列号: {exc}")
    # 首次选择优先显示有 USB 标识的端口，蓝牙和系统 COM 口仍可手动选择。
    ports = [p.device for p in sorted(infos, key=_win_port_order)] if IS_WINDOWS else hardware_ports()
    keys = port_identities(infos)
    return {"type": "ports", "ports": ports,
            "identities": {p: keys[p] for p in ports if p in keys}}


def readable_log(data: bytes, encoding: str) -> bool:
    # 分段读取可能只收到一个多字节字符的一部分，允许少量不完整字节。
    text = data.decode(encoding, errors="replace")
    if len(text) < 24 or len(set(text)) < 5:
        return False
    printable = sum(c in "\r\n\t" or (c.isprintable() and c != "\ufffd") for c in text)
    return printable >= len(text) * .95 and sum(c.isalnum() for c in text) >= 6


def probe_baud(reader, encoding: str, cancel=None) -> dict:
    """只打开一次串口，不发送探测指令，多个速率都可读时不猜测。"""
    rates = dict.fromkeys([115200, reader.baud, 9600, 57600, 38400, 19200, 230400, 460800, 921600])
    matches = []
    received = False
    # 即使当前自定义速率不受驱动支持，也能从标准速率开始。
    reader.baud = 115200
    reader.open()
    try:
        for rate in rates:
            if rate != reader.baud:
                try:
                    reader.set_baud(rate)
                except (ValueError, OSError):
                    continue  # 部分转接器不支持高波特率。
            sample = bytearray()
            for _ in range(3):
                if cancel is not None and cancel.is_set():
                    return {"cancelled": True}
                sample.extend(reader.read(512))
                if len(sample) >= 96:
                    break
            received |= bool(sample)
            if readable_log(sample, encoding):
                matches.append(rate)
                if len(matches) > 1:
                    return {"error": "多个波特率都能读到文本，请根据设备说明手动选择。"}
    finally:
        reader.close()
    if matches:
        return {"baud": matches[0]}
    if not received:
        return {"error": "未收到数据，请确认设备正在持续输出日志后重试。"}
    return {"error": "没有识别出可读的文本，请核对编码、通信参数或手动输入波特率。"}


def _cc_zero(value):
    return b"\x00" if isinstance(value, bytes) else 0


class SerialReader:
    """统一读取接口：macOS/Linux 走 termios，Windows 走 pyserial。"""

    def __init__(self, port: str, baud: int, bits=8, parity="N", stops=1, flow="none"):
        self.port = port
        self.baud = baud
        self._handle = None
        self.bits, self.parity, self.stops, self.flow = bits, parity, stops, flow

    def open(self) -> None:
        if IS_WINDOWS:
            if not HAS_PYSERIAL:
                raise RuntimeError(
                    "Windows 需要 pyserial，请先执行: pip install pyserial"
                )
            self._handle = serial.Serial(
                port=self.port,
                baudrate=self.baud,
                bytesize=self.bits,
                parity=self.parity,
                stopbits=self.stops,
                timeout=0.3,
                rtscts=self.flow == "hardware",
                xonxoff=self.flow == "software",
                write_timeout=2,
                dsrdtr=False,
            )
            return

        fd = os.open(self.port, os.O_RDWR | os.O_NOCTTY)
        try:
            original = termios.tcgetattr(fd)
        except Exception:
            os.close(fd)
            raise
        attrs = list(original)
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = getattr(termios, f"CS{self.bits}") | termios.CREAD | termios.CLOCAL
        if self.parity != "N":
            attrs[2] |= termios.PARENB
            if self.parity == "O":
                attrs[2] |= termios.PARODD
        if self.stops == 2:
            attrs[2] |= termios.CSTOPB
        if self.flow == "hardware":
            attrs[2] |= termios.CRTSCTS
        elif self.flow == "software":
            attrs[0] |= termios.IXON | termios.IXOFF
        attrs[3] = 0
        cc = list(attrs[6])
        cc[termios.VMIN] = _cc_zero(cc[termios.VMIN])
        cc[termios.VTIME] = _cc_zero(cc[termios.VTIME])
        attrs[6] = cc
        self._handle = (fd, original)
        try:
            speed = getattr(termios, f"B{self.baud}", None)
            attrs[4] = attrs[5] = speed or termios.B9600
            termios.tcsetattr(fd, termios.TCSANOW, attrs)
            if speed is None:
                fcntl.ioctl(fd, IOSSIOSPEED, struct.pack("L", self.baud))
            # 打开时保留设备刚输出的启动日志。探测时切换波特率才清除旧输入。
        except Exception:
            self.close()
            raise

    def set_baud(self, baud: int) -> None:
        if IS_WINDOWS:
            self._handle.baudrate = baud
            self._handle.reset_input_buffer()
        else:
            fd = self._handle[0]
            speed = getattr(termios, f"B{baud}", None)
            if speed is None:
                fcntl.ioctl(fd, IOSSIOSPEED, struct.pack("L", baud))
            else:
                attrs = termios.tcgetattr(fd)
                attrs[4] = attrs[5] = speed
                termios.tcsetattr(fd, termios.TCSANOW, attrs)
            termios.tcflush(fd, termios.TCIFLUSH)
        self.baud = baud

    def read(self, size: int = 4096) -> bytes:
        if IS_WINDOWS:
            return self._handle.read(size)
        fd = self._handle[0]
        ready, _, _ = select.select([fd], [], [], 0.3)
        if not ready:
            return b""
        chunk = os.read(fd, size)
        if not chunk:
            raise OSError("串口已断开")
        return chunk

    def write(self, data: bytes) -> int:
        if IS_WINDOWS:
            return self._handle.write(data)
        return os.write(self._handle[0], data)

    def close(self) -> None:
        if IS_WINDOWS:
            if self._handle is not None:
                self._handle.close()
            return
        fd, original = self._handle
        try:
            termios.tcsetattr(fd, termios.TCSANOW, original)
        except termios.error:
            pass
        os.close(fd)


def _sh(args: list[str]) -> str:
    try:
        return subprocess.run(
            args, capture_output=True, text=True, timeout=20
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def _int_prop(props: dict, key: str, default=None):
    try:
        return int(props[key])
    except (KeyError, TypeError, ValueError):
        return default


def _fmt_speed(v) -> str:
    if not v:
        return "-"
    v = int(v)
    if v >= 1_000_000_000:
        return f"{v / 1_000_000_000:g} Gb/s"
    if v >= 1_000_000:
        return f"{v / 1_000_000:g} Mb/s"
    return f"{v / 1_000:g} kb/s"


def _mac_usb_devices() -> list[dict]:
    """解析 ioreg -p IOUSB，返回带 VID/PID/速率/芯片识别的设备树。"""
    entries: list[dict] = []
    cur = None
    for line in _sh(["ioreg", "-p", "IOUSB", "-l", "-w", "0"]).splitlines():
        m = re.search(r"\+-o (.*?)\s*<class ([^,>]+)", line)
        if m:
            cur = {
                "depth": line.index("+-o") // 2,
                "name": m.group(1).strip(),
                "class": m.group(2).strip(),
                "props": {},
            }
            entries.append(cur)
            continue
        if cur is None:
            continue
        pm = re.search(r'"([^"]+)"\s*=\s*(.+?)\s*$', line)
        if pm:
            cur["props"][pm.group(1)] = pm.group(2).strip().rstrip(",").strip('"')

    devices: list[dict] = []
    for e in entries:
        if e["name"] == "Root" and e["class"] == "IORegistryEntry":
            continue
        if "UserClient" in e["class"]:
            continue
        p = e["props"]
        vid = _int_prop(p, "idVendor", 0)
        pid = _int_prop(p, "idProduct", 0)
        cls = _int_prop(p, "bDeviceClass", -1)
        chip = SERIAL_CHIPS.get((vid, pid))
        devices.append({
            "depth": e["depth"],
            "name": e["name"],
            "vid_pid": f"{vid:04x}:{pid:04x}" if vid or pid else "-",
            "speed": _fmt_speed(p.get("UsbLinkSpeed")),
            "serial": p.get("USB Serial Number", ""),
            "vendor": p.get("USB Vendor Name", ""),
            "product": p.get("USB Product Name", e["name"].split("@")[0]),
            "class_name": USB_CLASS_NAMES.get(cls, f"class {cls}"),
            "chip": chip[0] if chip else "",
            "driver": chip[1] if chip else "",
        })
    return devices


def _win_port_kind(port) -> str:
    hwid = (getattr(port, "hwid", "") or "").upper()
    desc = (getattr(port, "description", "") or "").lower()
    if hwid.startswith("BTH") or "bluetooth" in desc or "蓝牙" in desc:
        return "蓝牙虚拟串口"
    if (port.vid is not None and port.pid is not None) or hwid.startswith(("USB", "FTDIBUS")):
        return USB_PORT_KIND
    return "其他串口（可手动选择）"


def _win_port_order(port):
    return (_win_port_kind(port) != USB_PORT_KIND, port.device)


def _win_usb_devices(ports) -> list[dict]:
    devices: list[dict] = []
    for p in ports:
        if _win_port_kind(p) != USB_PORT_KIND:
            continue
        vid = int(p.vid or 0)
        pid = int(p.pid or 0)
        chip = SERIAL_CHIPS.get((vid, pid))
        devices.append({
            "depth": 1,
            "name": getattr(p, "description", "") or p.device,
            "vid_pid": f"{vid:04x}:{pid:04x}" if vid or pid else "-",
            "speed": "-",
            "serial": getattr(p, "serial_number", "") or "",
            "vendor": getattr(p, "manufacturer", "") or "",
            "product": getattr(p, "description", "") or p.device,
            "class_name": "串口设备",
            "chip": chip[0] if chip else "",
            "driver": "",
            "port": p.device,
        })
    return devices


def _port_kind(name: str) -> str:
    lower = name.lower()
    if any(k in lower for k in (
        "wchusbserial", "usbserial", "usbmodem", "slab", "pl2303", "ttyusb"
    )):
        return USB_PORT_KIND
    if "Bluetooth" in name:
        return "蓝牙虚拟串口"
    if "debug-console" in name:
        return "内核调试控制台（不可用于外设）"
    return "系统内置 / 非硬件串口"


# ---------- 固件烧录（--firmware-info / --detect-chip / --flash）----------
# 统一芯片表：规范名 -> (镜像头 chip_id, esptool --chip 参数)
# chip_id 取自 esptool 5.7.0 targets/*/IMAGE_CHIP_ID（已核对源码），是单一数据源。
# 修正了旧表多处错误：H2=16、P4=18、C5=23、H4=28（旧值 14/17/15/16 全错），并补全新型号。
# esp8266 基于 magic 值而非 IMAGE_CHIP_ID，其镜像头 chip_id 记为 None。
FLASH_CHIPS = {
    "ESP8266":   (None,  "esp8266"),
    "ESP32":     (0,     "esp32"),
    "ESP32-S2":  (2,     "esp32s2"),
    "ESP32-C3":  (5,     "esp32c3"),
    "ESP32-S3":  (9,     "esp32s3"),
    "ESP32-C2":  (12,    "esp32c2"),
    "ESP32-C6":  (13,    "esp32c6"),
    "ESP32-H2":  (16,    "esp32h2"),
    "ESP32-P4":  (18,    "esp32p4"),
    "ESP32-C61": (20,    "esp32c61"),
    "ESP32-C5":  (23,    "esp32c5"),
    "ESP32-H21": (25,    "esp32h21"),
    "ESP32-H4":  (28,    "esp32h4"),
    "ESP32-E22": (31,    "esp32e22"),
    "ESP32-S31": (32,    "esp32s31"),
}
# 历史/非量产 chip_id：ESP32-S2 beta 固件的镜像头仍是 1
FLASH_CHIP_ID_ALIAS = {1: "ESP32-S2 (beta)"}

# 由统一表派生：镜像 chip_id -> 规范名；--chip 参数 -> 规范名
FLASH_CHIP_ID_NAME = {
    cid: name for name, (cid, arg) in FLASH_CHIPS.items() if cid is not None
}
FLASH_CHIP_ID_NAME.update(FLASH_CHIP_ID_ALIAS)
FLASH_CHIP_ARG_NAME = {
    arg: name for name, (cid, arg) in FLASH_CHIPS.items()
}
# 所有合法 --chip 参数，供归一化匹配使用
_FLASH_CHIP_ARGS = sorted({arg for _, (_, arg) in FLASH_CHIPS.items()}, key=len, reverse=True)


def _norm_chip(name):
    """芯片名归一化：转小写并去掉横杠/下划线/空格，统一各种输出格式。"""
    return re.sub(r"[\s_-]", "", (name or "").lower())


def _flash_chip_arg_from_name(name):
    """把 esptool 输出或固件的芯片名映射到 --chip 参数。

    归一化后按参数长度降序前缀匹配，保证：
      - ESP32C3 / ESP32-C3 / esp32 c3 都能命中 esp32c3；
      - esp32c61 先于 esp32c6、esp32c3 先于 esp32 命中，不会被短前缀吞掉；
      - ESP32-D0WDQ6 / ESP32-PICO-D4 等具体型号仍归一到 esp32。
    """
    key = _norm_chip(name)
    if not key:
        return None
    for arg in _FLASH_CHIP_ARGS:
        if key.startswith(arg):
            return arg
    return None


def _esptool_candidates(selected):
    """只查找已知安装目录，不递归扫描工程或用户文件。"""
    if selected:
        if selected == "@module":
            yield "共享 Python", None
        elif os.path.isabs(selected) and Path(selected).name.lower() in ("esptool", "esptool.exe", "esptool.py"):
            yield "手动指定", Path(selected)
        return

    if importlib.util.find_spec("esptool") is not None:
        yield "共享 Python", None

    names = ("esptool.exe", "esptool.py") if IS_WINDOWS else ("esptool", "esptool.py")
    bin_dir = "Scripts" if IS_WINDOWS else "bin"
    home = Path.home()
    roots = [home / ".espressif"]
    if os.getenv("IDF_TOOLS_PATH"):
        roots.insert(0, Path(os.environ["IDF_TOOLS_PATH"]))
    if IS_WINDOWS:
        roots.append(Path(os.environ.get("SystemDrive", "C:") + "/Espressif"))

    def directories():
        if os.getenv("IDF_PYTHON_ENV_PATH"):
            yield "ESP-IDF", Path(os.environ["IDF_PYTHON_ENV_PATH"]) / bin_dir
        for folder in os.environ.get("PATH", "").split(os.pathsep):
            if os.path.isabs(folder):
                yield "PATH", Path(folder)
        for root in roots:
            for pattern in (f"tools/python/*/venv/{bin_dir}", f"python_env/*/{bin_dir}", "tools/shims/*"):
                for folder in sorted(root.glob(pattern), reverse=True):
                    yield "ESP-IDF", folder
        yield "PlatformIO", home / ".platformio" / "penv" / bin_dir
        arduino = (Path(os.environ.get("LOCALAPPDATA") or home) / "Arduino15"
                   if IS_WINDOWS else home / "Library/Arduino15")
        for folder in sorted(arduino.glob("packages/esp32/tools/esptool_py/*"), reverse=True):
            yield "Arduino", folder
        yield "用户安装", home / ".local" / "bin"
        if IS_WINDOWS:
            for key, pattern in (("LOCALAPPDATA", "Programs/Python/Python*/Scripts"),
                                 ("APPDATA", "Python/Python*/Scripts")):
                if os.getenv(key):
                    for folder in sorted(Path(os.environ[key]).glob(pattern), reverse=True):
                        yield "Python Scripts", folder
        else:
            for folder in ("/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"):
                yield "系统安装", Path(folder)
            for folder in sorted((home / "Library/Python").glob("*/bin"), reverse=True):
                yield "用户安装", folder

    seen = set()
    for source, folder in directories():
        if not folder.is_absolute() or folder in seen:
            continue
        seen.add(folder)
        for name in names:
            yield source, folder / name


def _esptool_command(path):
    if path is None:
        return (sys.executable, "-m", "esptool")
    if not path.is_file():
        return None
    if path.suffix.lower() == ".py":
        # 从虚拟环境启动脚本时保留它自己的依赖和解释器，不解析 Python 符号链接。
        python = path.with_name("python.exe" if IS_WINDOWS else "python")
        if python.is_file():
            return (str(python), str(path))
        if IS_WINDOWS or not os.access(path, os.X_OK):
            return (sys.executable, str(path))
    elif IS_WINDOWS and path.suffix.lower() != ".exe":
        return None
    if IS_WINDOWS or os.access(path, os.X_OK):
        return (str(path),)
    return None


@lru_cache(maxsize=32)
def _esptool_version(command):
    try:
        probe = subprocess.run([*command, "version"], capture_output=True, text=True,
                               errors="replace", timeout=5, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        return ""
    if probe.returncode:
        return ""
    text = (probe.stdout or "") + "\n" + (probe.stderr or "")
    match = re.search(r"(?im)^\s*esptool(?:\.py)?\s+v?(\d+\.\d+[.\w+-]*)", text)
    return match.group(1) if match else ""


def _find_esptool():
    selected = os.getenv("FAC_ESPTOOL_PATH", "")
    expected = os.getenv("FAC_ESPTOOL_VERSION", "")
    deadline = time.monotonic() + 15
    for source, path in _esptool_candidates(selected):
        if time.monotonic() >= deadline:
            break
        command = _esptool_command(path)
        if command is None:
            continue
        version = _esptool_version(command)
        if version and (not expected or expected == version):
            return command, {
                "ok": True, "version": version, "source": source, "module": path is None,
                "path": str(path) if path else sys.executable,
                "detail": f"esptool v{version} · {source}",
            }
    if selected:
        return None, {"ok": False, "path": selected,
                      "detail": "指定的 esptool 不可用，请检查路径、执行权限和版本，或切换到自动查找"}
    return None, {"ok": False, "detail": "未找到可用的 esptool，可选择已安装的工具或在共享 Python 中安装",
                  "hint": _pip_install("esptool")}


def _resolve_esptool():
    command, _ = _find_esptool()
    return list(command) if command else None


def _esptool_subcommand(base, name):
    # esptool 5 使用连字符，4 及更早版本使用下划线。
    major = int(_esptool_version(tuple(base)).split(".")[0] or 0)
    return name if major >= 5 else name.replace("-", "_")


def _esptool_ops(base):
    return _esptool_subcommand(base, "erase-flash"), _esptool_subcommand(base, "write-flash")


def _run_esptool_read(base, subcommand, port, baud, timeout=30, arguments=()):
    """执行一个只读 esptool 子命令，返回 (成功?, 合并输出文本)。"""
    args = base + ["--port", port, "--baud", str(baud), _esptool_subcommand(base, subcommand), *arguments]
    try:
        proc = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as exc:
        return False, f"执行 {subcommand} 失败: {exc}"
    text = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
    return proc.returncode == 0, text


def device_info(port: str, baud: int = 115200) -> dict:
    """读取设备侧信息（只读，不写 Flash）：芯片、Flash、MAC、SFDP、安全配置。

    esptool 一次调用只执行一个操作，因此逐条调用并把结果汇总。
    每条独立容错：单项失败不影响其它项，全部失败才返回 ok=False。
    读取要求设备处于 ROM 下载模式（与烧录一致）；读取期间 App 必须先停止实时采集。
    """
    base = _resolve_esptool()
    if base is None:
        return {"ok": False, "error": "esptool 不可用，请重新检测或选择工具路径"}
    if not port:
        return {"ok": False, "error": "请先选择串口 (-p)"}

    result = {
        "ok": True,
        "port": port,
        "baud": baud,
        "chip": {},
        "flash": {},
        "sfdp": {},
        "security": {},
        "mac": {},
        "warnings": [],
        "items": {},  # 每项 {ok, raw}，便于 UI 展示原始输出
    }
    any_ok = False

    # 1) 芯片型号（复用 detect_chip，拿到规范名/arch/chip_arg）
    chip = detect_chip(port, baud)
    result["chip"] = chip
    result["items"]["chip"] = {"ok": bool(chip.get("ok")), "raw": chip.get("raw", "")}
    any_ok = any_ok or bool(chip.get("ok"))

    # 2) Flash ID：厂商 / 设备 / 容量
    ok, text = _run_esptool_read(base, "flash-id", port, baud)
    result["items"]["flash"] = {"ok": ok, "raw": text}
    if ok:
        any_ok = True
        mfg = re.search(r"Manufacturer:\s*([0-9a-fA-Fx]+)", text)
        dev = re.search(r"Device:\s*([0-9a-fA-Fx]+)", text)
        size = re.search(r"Detected flash size:\s*(.+)", text)
        result["flash"] = {
            "manufacturer": mfg.group(1) if mfg else "",
            "device": dev.group(1) if dev else "",
            "size": size.group(1).strip() if size else "",
        }

    # 3) MAC 地址
    ok, text = _run_esptool_read(base, "read-mac", port, baud)
    result["items"]["mac"] = {"ok": ok, "raw": text}
    if ok:
        any_ok = True
        macs = {}
        # 先把 \s* 放进冒号两侧，兼容 "MAC        : xx" 的对齐格式；
        # 长标签（BASE MAC / MAC_EXT）优先匹配，避免 "MAC" 抢先命中子串。
        for label in ("BASE MAC", "MAC_EXT", "MAC"):
            mm = re.search(rf"{re.escape(label)}\s*:\s*([0-9a-fA-F:]+)", text)
            if mm:
                macs[label.replace(" ", "_").lower()] = mm.group(1).strip()
        result["mac"] = macs

    # 4) 从地址 0 读取 4 字节 SFDP 签名，Flash 容量由 flash-id 返回。
    ok, text = _run_esptool_read(
        base, "read-flash-sfdp", port, baud, timeout=25, arguments=("0", "4")
    )
    result["items"]["sfdp"] = {"ok": ok, "raw": text}
    if ok:
        any_ok = True
        cap = re.search(r"Capacity:\s*(.+)", text)
        result["sfdp"] = {"capacity": cap.group(1).strip() if cap else ""}

    # 5) 安全配置：Flash 加密 / 安全启动状态（决定能否读回明文固件）
    ok, text = _run_esptool_read(base, "get-security-info", port, baud, timeout=40)
    result["items"]["security"] = {"ok": ok, "raw": text}
    if ok:
        any_ok = True
        enc = re.search(r"Flash encryption(?:\s+is\s+|\s*:\s*)(enabled|disabled)\b", text, re.I)
        boot = re.search(r"Secure Boot[^\n]*?:\s*(Enabled|Disabled)", text, re.I)
        result["security"] = {
            "flashEncryption": enc.group(1).lower() if enc else "",
            "secureBoot": boot.group(1).capitalize() if boot else "",
        }
        if enc and enc.group(1).lower() == "enabled":
            result["warnings"].append("Flash 加密已启用：read-flash 读回的是密文，无法解析固件镜像。")

    if not any_ok:
        result["ok"] = False
        result["error"] = "所有读取项均失败，请确认端口正确、设备已进入下载模式且未被占用"
    return result


_APP_MAGIC = bytes.fromhex("3254cdab")  # ESP-IDF esp_app_desc_t
_PARTITION_TABLE = 0x8000


def _has_flash_layout(data):
    """完整备份可能在地址 0 误写了应用，仅凭应用描述符无法区分。"""
    if data[_PARTITION_TABLE:_PARTITION_TABLE+2] != b'\xaa\x50':
        return False
    try:
        _flash_partitions(data)
    except ValueError:
        return False
    return True


def _image_bounds(data, offset, limit, *, application):
    """校验一个 ESP-IDF 镜像的段边界和摘要，返回芯片 ID 和结束位置。"""
    limit = min(limit, len(data))
    if offset + 32 > limit or data[offset] != 0xe9 or not 1 <= data[offset + 1] <= 16:
        raise ValueError(f"0x{offset:x} 处未找到有效的 ESP 镜像头")
    has_descriptor = data[offset+32:offset+36] == _APP_MAGIC
    if not application and has_descriptor:
        raise ValueError("引导区检测到应用镜像，请核对烧录起点和固件类型")
    if application and not has_descriptor:
        raise ValueError("缺少 ESP-IDF 应用描述，无法确认应用镜像")
    cursor = offset + 24
    segments = []
    for _ in range(data[offset + 1]):
        if cursor + 8 > limit:
            raise ValueError("固件段头不完整")
        size = int.from_bytes(data[cursor + 4:cursor + 8], "little")
        cursor += 8
        if cursor + size > limit:
            raise ValueError("固件不完整或超出分区大小")
        segments.append(memoryview(data)[cursor:cursor + size])
        cursor += size
    end = (cursor + 16) & ~15
    if end > limit:
        raise ValueError("固件缺少校验数据")
    if data[offset + 23] == 1:
        if end + 32 > limit or hashlib.sha256(memoryview(data)[offset:end]).digest() != data[end:end + 32]:
            raise ValueError("固件 SHA-256 校验失败，请重新获取完整文件")
    # 镜像摘要和 ROM 使用的段校验和是两个独立字段。
    checksum = 0xef
    for segment in segments:
        for byte in segment:
            checksum ^= byte
    if checksum != data[end - 1]:
        raise ValueError("固件校验和错误")
    return int.from_bytes(data[offset + 12:offset + 14], "little"), end + (32 if data[offset+23] == 1 else 0)


def _check_image(data, offset, limit, *, application):
    return _image_bounds(data, offset, limit, application=application)[0]


def _merged_app_offset(data, chip_id, capacity):
    """只接受标准 ESP-IDF 分区表，并验证首个启动应用确实包含在整包内。"""
    table = data[_PARTITION_TABLE:_PARTITION_TABLE + 0xc00]
    apps = []
    ranges = []
    for pos in range(0, len(table) - 31, 32):
        entry = table[pos:pos + 32]
        if entry[:2] == b'\xeb\xeb':
            if hashlib.md5(table[:pos]).digest() != entry[16:]:
                raise ValueError("整包分区表 MD5 校验失败")
            break
        if entry[:2] != b'\xaa\x50':
            raise ValueError("无法验证 0x8000 分区表，请使用含引导程序和分区表的标准整包")
        start = int.from_bytes(entry[4:8], "little")
        size = int.from_bytes(entry[8:12], "little")
        if (not size or start < 0x9000 or start % 0x1000 or start + size > capacity
                or any(start < end and start + size > begin for begin, end in ranges)):
            raise ValueError("整包分区重叠、未对齐或超出 Flash 容量")
        ranges.append((start, start + size))
        if entry[2] == 0 and entry[3] in (0, 0x10):
            apps.append((entry[3], start, size))
    else:
        raise ValueError("未找到带校验的标准分区表，无法确认整包布局")
    if not apps:
        raise ValueError("整包缺少 factory 或 ota_0 应用分区")
    _, offset, size = min(apps)
    if offset % 0x10000:
        raise ValueError("整包中缺少可启动的 ESP-IDF 应用镜像")
    if _check_image(data, offset, offset + size, application=True) != chip_id:
        raise ValueError("整包中的引导程序与应用芯片型号不一致")
    return offset


def firmware_info(path: str) -> dict:
    """以镜像内容区分应用包与从 Flash 起点写入的合并包，不依据文件名猜地址。"""
    p = os.path.expanduser(path)
    try:
        if os.path.getsize(p) > 128 * 1024 * 1024:
            raise ValueError("固件超过支持的 128 MiB 上限")
        data = Path(p).read_bytes()
        merged = data[32:36] != _APP_MAGIC
        if not merged and _has_flash_layout(data):
            raise ValueError("检测到分区表，但起点为应用镜像，不能作为有效整包或应用单包烧录")
        start = 0
        if merged:
            # ESP32 / S2 等整包开头留白，引导程序并不一定从文件首字节开始。
            start = next((n for n in (0, 0x1000, 0x2000) if data[n:n+1] == b'\xe9'), 0)
        chip_id = _check_image(data, start, _PARTITION_TABLE if merged else len(data), application=not merged)
        head = data[start:start + 24]
        size_code, speed_code = head[3] >> 4, head[3] & 0x0f
        flash_mb = 1 << size_code if size_code <= 7 else None
        app_offset = 0
        if merged:
            boot_offset = 0x1000 if chip_id in (0, 2) else 0x2000 if chip_id in (18, 23, 28, 32) else 0
            if chip_id not in FLASH_CHIP_ID_NAME or start != boot_offset or not flash_mb:
                raise ValueError("无法确认整包的引导地址或容量，请核对固件与芯片型号")
            capacity = flash_mb * 1024 * 1024
            if len(data) > capacity:
                raise ValueError("整包大小超出镜像声明的 Flash 容量")
            app_offset = _merged_app_offset(data, chip_id, capacity)
    except (OSError, ValueError) as error:
        return {"ok": False, "error": str(error)}
    app = data[app_offset:app_offset + 512]
    version = app[48:80].split(b'\0', 1)[0].decode("utf-8", "replace")
    return {
        "ok": True, "file": p, "name": os.path.basename(p), "size": len(data),
        "image_type": "merged" if merged else "app",
        "app_offset": hex(app_offset) if merged else None,
        "chip_id": chip_id, "chip_name": FLASH_CHIP_ID_NAME.get(chip_id, f"未知({chip_id})"),
        "segments": app[1], "entry": f"0x{int.from_bytes(app[4:8], 'little'):08x}",
        "flash_mode": {0: "QIO", 1: "QOUT", 2: "DIO", 3: "DOUT"}.get(head[2], str(head[2])),
        "flash_mb": flash_mb, "flash_mhz": {0: 40, 1: 26, 2: 20, 15: 80}.get(speed_code),
        "sha256": hashlib.sha256(data).hexdigest(), "version": version,
        "strings": [s.decode("ascii") for s in re.findall(rb"[\x20-\x7e]{4,}", app)[:12]],
    }


# 托管烧录独占一个桥接进程。取消和启动下一阶段共用锁，防止擦除结束后又开始写入。
_flash_lock = threading.Lock()
_flash_cancelled = threading.Event()
_active_tool = None


def _watch_flash_input():
    try:
        while os.read(sys.stdin.fileno(), 1):
            pass
    except OSError:
        pass
    _cancel_flash()


def _cancel_flash():
    _flash_cancelled.set()
    with _flash_lock:
        child = _active_tool
        if child is None or child.poll() is not None:
            return
        try:
            if IS_WINDOWS:
                # Windows 的 esptool.exe 可能是拉起 Python 的启动器。
                subprocess.run(["taskkill", "/PID", str(child.pid), "/T", "/F"],
                               capture_output=True, timeout=3, check=True)
            else:
                os.killpg(child.pid, signal.SIGKILL)
        except (OSError, subprocess.SubprocessError):
            child.kill()


@contextmanager
def _tool_process(command, **options):
    global _active_tool
    with _flash_lock:
        if _flash_cancelled.is_set():
            raise OSError("操作已取消")
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                                 start_new_session=not IS_WINDOWS, **options)
        _active_tool = child
    try:
        yield child
    finally:
        if child.poll() is None:
            child.kill()
        child.wait()
        with _flash_lock:
            _active_tool = None


def detect_chip(port: str, baud: int = 115200) -> dict:
    """连接设备读取芯片型号，返回 arch id 与 --chip 参数。"""
    base = _resolve_esptool()
    if base is None:
        return {"ok": False, "error": "esptool 不可用，请重新检测或选择工具路径"}
    args = base + ["--port", port, "--baud", str(baud), _esptool_subcommand(base, "chip-id")]
    try:
        with _tool_process(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           text=True, errors="replace") as proc:
            text, _ = proc.communicate(timeout=45)
    except (OSError, subprocess.SubprocessError) as exc:
        return {"ok": False, "error": f"读取芯片失败: {exc}"}
    if proc.returncode != 0:
        return {"ok": False, "error": f"读取芯片失败（退出码 {proc.returncode}）", "raw": text[-800:]}
    name = None
    # 兼容 "Chip is ESP32-C3 ..." 与 "Chip type: ESP32-C3 ..." 两种输出；
    # 正则放宽到 ESP(32|8266)，覆盖 ESP8266 及未来新型号。
    m = re.search(r"Chip is (ESP[\w-]*)", text, re.I)
    if not m:
        m = re.search(r"Chip type:\s*(ESP[\w-]*)", text, re.I)
    if m:
        name = m.group(1)
    chip_arg = _flash_chip_arg_from_name(name)
    if chip_arg is None:
        return {"ok": False, "error": "无法识别芯片型号，请确认端口正确且设备已连接", "raw": text[-800:]}
    # 从统一表反查规范名与 arch id，避免多处硬编码不一致
    canonical = FLASH_CHIP_ARG_NAME.get(chip_arg, chip_arg.upper())
    arch = FLASH_CHIPS.get(canonical, (None, None))[0]
    mac = re.search(r"\bMAC\s*:\s*((?:[\da-f]{2}:){5}[\da-f]{2})\b", text, re.I)
    return {
        "ok": True,
        "port": port,
        "chip_name": canonical,
        "mac": mac[1].lower() if mac else "",
        "chip_arg": chip_arg,
        "chip_id": arch,
        "raw": text.strip()[-500:],
    }


# v4: Writing at 0x... (54 %)；v5: Writing at 0x... ━━━ 11.2% 112.00kB/...
_WRITE_PROGRESS = re.compile(r"\bWriting at\s+0x[\da-f]+.*?(?<![\d.+-])(\d{1,3}(?:\.\d+)?)\s*%", re.I)
_TERMINAL_ESCAPE = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]")


def _esptool_lines(stream):
    """按 CR 或 LF 立即交付进度，避免等到下一个输出块才处理单独的回车。"""
    pending = b""
    while chunk := stream.read1(4096):
        lines = re.split(rb"[\r\n]", pending + chunk)
        pending = lines.pop()
        for line in lines:
            if line:
                yield line
    if pending:
        yield pending


def _stream_esptool(cmd, op: str, start_extra: dict | None = None,
                    suppress_done: bool = False) -> dict:
    """启动 esptool 子进程并逐行输出进度帧。op 为 'flash' 或 'erase'。
    suppress_done=True 时不发 flash_done（用于 erase-first 的中间擦除阶段，
    避免 UI 先闪一下"擦除完成"再进入烧录）。"""
    emit({"type": "flash_start", "op": op, "command": " ".join(cmd), **(start_extra or {})})
    failure = ''
    try:
        with _tool_process(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env={**os.environ, "PYTHONUNBUFFERED": "1", "PYTHONIOENCODING": "utf-8"},
        ) as proc:
            assert proc.stdout is not None
            with proc.stdout:
                for line in _esptool_lines(proc.stdout):
                    raw = _TERMINAL_ESCAPE.sub(b"", line).decode("utf-8", errors="replace").strip()
                    if not raw:
                        continue
                    if re.search(r'error|failed|timeout|invalid|denied|mismatch|corrupt', raw, re.I):
                        failure = raw[:400]
                    match = _WRITE_PROGRESS.search(raw)
                    pct = float(match[1]) if match else None
                    if pct is not None and pct > 100:
                        pct = None
                    emit({"type": "flash_output", "op": op, "line": raw, "percent": pct})
            code = proc.wait()
    except OSError as exc:
        emit({"type": "flash_error", "op": op, "message": f"启动 esptool 失败: {exc}"})
        return {"ok": False}
    if code == 0:
        if not suppress_done:
            emit({"type": "flash_done", "op": op,
                  "message": "擦除完成" if op == "erase" else "烧录完成"})
        return {"ok": True}
    message = f"esptool 退出码 {code}"
    if failure:
        message += f" · {failure}"
    emit({"type": "flash_error", "op": op, "message": message, "code": code})
    return {"ok": False, "code": code}


def run_erase(port, baud, yes, skip_check=False) -> dict:
    """全片擦除 Flash（erase_flash）。输出进度帧，返回最终结果。"""
    dev = detect_chip(port, baud)
    emit({"type": "chip_info", "device": dev, "firmware": {}})
    if not dev.get("ok") and not skip_check:
        emit({"type": "flash_error", "op": "erase",
              "message": dev.get("error", "无法读取设备芯片"), "needConfirm": True})
        return {"ok": False}

    base = _resolve_esptool()
    if base is None:
        emit({"type": "flash_error", "op": "erase", "message": "esptool 不可用或版本已变化，请重新检测后再擦除"})
        return {"ok": False}
    chip_arg = (dev.get("chip_arg") if dev.get("ok") else None) or "esp32c3"
    erase_cmd, _ = _esptool_ops(base)
    cmd = base + ["--port", port, "--chip", chip_arg, "--baud", str(baud), erase_cmd]
    printable = " ".join(cmd)
    if not yes:
        emit({
            "type": "flash_preview", "op": "erase",
            "message": "预演模式，未擦除。确认后加 --yes 真正擦除。",
            "command": printable, "operation": "擦除整片 Flash",
        })
        return {"ok": True, "preview": True}
    if not dev.get("ok"):
        emit({"type": "flash_warning", "op": "erase",
              "message": "未能读取芯片型号，使用默认参数擦除，请确认端口无误"})
    return _stream_esptool(cmd, "erase", {"operation": "擦除整片 Flash"})


def run_flash(path, port, baud, address, yes, skip_check=False, erase_first=False, expected_hash=None) -> dict:
    """校验芯片后烧录固件。输出进度 JSON 行，返回最终结果。erase_first=True 时先整片擦除。"""
    info = firmware_info(path)
    if not info.get("ok"):
        emit({"type": "flash_error", "message": info["error"]})
        return {"ok": False}

    try:
        addr = int(str(address), 0)
    except ValueError:
        emit({"type": "flash_error", "message": f"地址格式错误: {address}"})
        return {"ok": False}

    if expected_hash and expected_hash != info["sha256"]:
        emit({"type": "flash_error", "message": "固件内容已变化，请重新解析后再烧录"})
        return {"ok": False}
    merged = info["image_type"] == "merged"
    if merged and (addr != 0 or skip_check):
        emit({"type": "flash_error", "message": "整包必须从 0x0 写入，且不能跳过芯片校验"})
        return {"ok": False}
    if not merged and erase_first:
        emit({"type": "flash_error", "message": "应用镜像不含引导程序和分区表，禁止先整片擦除"})
        return {"ok": False}
    limit = (info["flash_mb"] or 128) * 1024 * 1024
    if not merged and (addr < 0x10000 or addr % 0x10000 or addr + info["size"] > limit):
        emit({"type": "flash_error", "message": "应用地址须按 64 KiB 对齐、至少为 0x10000，且固件不能超出 Flash 容量"})
        return {"ok": False}

    dev = detect_chip(port, baud)
    emit({"type": "chip_info", "device": dev, "firmware": {
        "chip_id": info["chip_id"], "chip_name": info["chip_name"],
    }})
    if not dev.get("ok"):
        if not skip_check:
            emit({"type": "flash_error", "message": dev.get("error", "无法读取设备芯片"), "needConfirm": True})
            return {"ok": False}
    elif dev.get("chip_id") != info["chip_id"] and not skip_check:
        emit({
            "type": "chip_mismatch",
            "message": "芯片型号不匹配，已阻止烧录",
            "firmware_chip": info["chip_name"],
            "device_chip": dev["chip_name"],
            "detail": "请更换与设备芯片匹配的固件。",
        })
        return {"ok": False}

    base = _resolve_esptool()
    if base is None:
        emit({"type": "flash_error", "message": "esptool 不可用或版本已变化，请重新检测工具路径"})
        return {"ok": False}
    chip_arg = (dev.get("chip_arg") if dev.get("ok") else None) or _flash_chip_arg_from_name(info["chip_name"])
    if chip_arg is None:
        # 从镜像 chip_id 回退到 --chip 参数，覆盖所有已收录型号（含 C6/P4 等）
        chip_arg = FLASH_CHIPS.get(
            FLASH_CHIP_ID_NAME.get(info["chip_id"], ""), (None, "esp32")
        )[1] or "esp32"

    erase_cmd, write_cmd = _esptool_ops(base)
    common = ["--port", port, "--chip", chip_arg, "--baud", str(baud)]
    write_cmd_full = base + common + [write_cmd, hex(addr), path]
    erase_cmd_full = base + common + [erase_cmd]
    # esptool 一次调用只执行一个操作："先擦后写"必须拆成两次独立调用。
    # 预演时把两条命令都展示出来，便于用户核对。
    printable = (" ".join(erase_cmd_full) + "\n" if erase_first else "") + " ".join(write_cmd_full)
    preview_command = {
        "command": printable, "image_type": info["image_type"], "baud": baud,
        "commands": ([erase_cmd_full] if erase_first else []) + [write_cmd_full],
    }
    if not yes:
        emit({
            "type": "flash_preview", "op": "flash",
            "message": "预演模式，未写入。确认后加 --yes 真正烧录。",
            **preview_command,
            "firmware": info["name"], "chip": info["chip_name"], "address": hex(addr),
            "eraseFirst": bool(erase_first), "sha256": info["sha256"], "device": dev,
        })
        return {"ok": True, "preview": True}

    # 检测芯片可能耗时数十秒。先确认文件仍与解析时一致，擦除和写入期间只用私有副本。
    try:
        with tempfile.TemporaryDirectory(prefix="fac-flash-") as folder:
            snapshot = Path(folder) / "firmware.bin"
            digest = hashlib.sha256()
            with open(info["file"], "rb") as source, snapshot.open("xb") as target:
                remaining = info["size"]
                while remaining and (chunk := source.read(min(remaining, 1024 * 1024))):
                    target.write(chunk)
                    digest.update(chunk)
                    remaining -= len(chunk)
                if remaining or source.read(1) or digest.hexdigest() != info["sha256"]:
                    emit({"type": "flash_error", "message": "固件内容已变化，请重新解析后再烧录"})
                    return {"ok": False}
            return _write_verified_image(info, addr, skip_check, erase_first, erase_cmd_full,
                                         write_cmd_full[:-1] + [str(snapshot)], preview_command)
    except OSError as exc:
        emit({"type": "flash_error", "message": f"准备烧录文件失败：{exc}"})
        return {"ok": False}


def _write_verified_image(info, addr, skip_check, erase_first, erase_cmd_full,
                          write_cmd_full, preview_command):
    if skip_check:
        emit({"type": "flash_warning", "message": "已跳过芯片校验，请自行确认固件与硬件匹配"})

    # 擦除阶段先跑；不发 flash_done，避免 UI 误判为整体完成。
    if erase_first:
        emit({"type": "flash_output", "op": "flash",
              "line": "第 1/2 步：整片擦除 Flash…"})
        erased = _stream_esptool(erase_cmd_full, "flash", {
            "command": " ".join(erase_cmd_full), "firmware": info["name"],
            "chip": info["chip_name"], "address": hex(addr), "size": info["size"],
            "eraseFirst": True, "phase": "erase",
        }, suppress_done=True)
        if not erased.get("ok"):
            return erased
        emit({"type": "flash_output", "op": "flash",
              "line": "第 2/2 步：写入固件…"})

    return _stream_esptool(write_cmd_full, "flash", {
        **preview_command, "firmware": info["name"],
        "chip": info["chip_name"], "address": hex(addr), "size": info["size"],
        "eraseFirst": bool(erase_first),
    })


def _python_install_hint() -> str:
    if IS_WINDOWS:
        return "安装 Python 3.12+（python.org），勾选 Add Python to PATH 后重启 App"
    if sys.platform == "darwin":
        return "执行 brew install python@3.12 后重启 App"
    return "安装 Python 3.12+ 后重启 App"


def _pip_install(package: str) -> str:
    name = f'"{sys.executable}"'
    return f"{name} -m pip install {package}"


def check_environment() -> dict:
    """检测脚本运行所需环境：Python 版本、pyserial、esptool。

    只输出一条 {"type": "env", ...} JSON 帧；缺失项附带安装命令与用途说明。
    """
    version = platform.python_version()
    py_ok = sys.version_info >= (3, 12)
    python = {
        "ok": py_ok,
        "required": True,
        "version": version,
        "executable": sys.executable,
        "detail": f"Python {version}（{sys.executable}）" if py_ok
                  else f"Python {version} 版本过低，需要 3.12+",
        "hint": _python_install_hint(),
        "neededFor": "全部功能",
    }

    if HAS_PYSERIAL:
        serial_version = (
            getattr(serial, "VERSION", None)
            or getattr(serial, "__version__", None)
            or "已安装"
        )
        pyserial = {
            "ok": True,
            "required": IS_WINDOWS,
            "version": str(serial_version),
            "detail": f"pyserial {serial_version} 已安装",
            "neededFor": "串口枚举与读取",
        }
    else:
        pyserial = {
            "ok": False,
            "required": IS_WINDOWS,
            "detail": (
                "未安装 pyserial，Windows 下无法枚举与读取串口"
                if IS_WINDOWS else
                "未安装 pyserial（macOS/Linux 使用内置 termios 后端，实时采集无需安装）"
            ),
            "hint": _pip_install("pyserial"),
            "neededFor": "串口枚举与读取（Windows 必需）",
        }

    _, esptool = _find_esptool()
    esptool.update(required=False, neededFor="固件烧录")

    return {
        "type": "env",
        "time": datetime.datetime.now().isoformat(timespec="seconds"),
        "platform": "Windows" if IS_WINDOWS else ("macOS" if sys.platform == "darwin" else "Linux"),
        "python": python,
        "pyserial": pyserial,
        "esptool": esptool,
        "basicOk": python["ok"] and (pyserial["ok"] or not pyserial["required"]),
        "flashOk": python["ok"] and esptool["ok"] and (not IS_WINDOWS or pyserial["ok"]),
        "allOk": python["ok"] and pyserial["ok"] and esptool["ok"],
    }


def scan_devices() -> dict:
    """汇总设备树、串口节点、可用端口与未绑定芯片诊断。"""
    if IS_WINDOWS:
        try:
            infos = sorted(serial_ports.comports(), key=_win_port_order) if HAS_PYSERIAL else []
        except Exception as exc:
            return {"message": f"枚举串口失败: {exc}"}
        devices = _win_usb_devices(infos)
        ports = [{"path": p.device, "kind": _win_port_kind(p)} for p in infos]
    else:
        devices = _mac_usb_devices()
        ports = [{"path": path, "kind": _port_kind(os.path.basename(path))} for path in list_ports()]
    usable = [p["path"] for p in ports if p["kind"] == USB_PORT_KIND]
    unbound = [
        {"product": d["product"], "vid_pid": d["vid_pid"], "chip": d["chip"], "driver": d["driver"]}
        for d in devices if d["chip"] and not usable
    ]
    return {
        "time": datetime.datetime.now().isoformat(timespec="seconds"),
        "platform": "Windows" if IS_WINDOWS else "macOS",
        "devices": devices,
        "ports": ports,
        "usable_ports": usable,
        "unbound_chips": unbound,
    }


def classify(raw: str) -> dict:
    """把一行原始串口文本解析为结构化字段。"""
    text = raw.strip()
    level = "info"
    tag = ""
    message = text
    match = IDF_LINE.match(text)
    if match:
        level = LEVEL_NAME.get(match.group(1), "info")
        tag = match.group(3).strip()
        message = match.group(4).strip()
    else:
        match = LEVEL_PREFIX.match(text)
        if match:
            level = LEVEL_NAME.get(match.group(1), "info")
            tag = match.group(2).strip()
            message = match.group(3).strip()
        else:
            match = TAG_LINE.match(text)
            if match:
                tag = match.group(1).strip()
                message = match.group(2).strip()
                lowered = tag.upper()
                if lowered in LEVEL_NAME:
                    level = LEVEL_NAME[lowered]
                    tag = ""
    if re.search(r"invalid header:\s*0xffffffff", text, re.I):
        level, tag = "error", "Boot"
    metrics = {}
    for key, pattern in METRIC_PATTERNS.items():
        found = pattern.search(message)
        if found:
            metrics[key] = int(found.group(1))
    # "minimum free ram" 也含 "free ram"：仅在未命中 min 时才记普通 free ram。
    min_hit = MIN_FREE_RAM.search(message)
    for hit in FREE_RAM.finditer(message):
        if min_hit and hit.start() >= min_hit.start() and hit.end() <= min_hit.end():
            continue
        metrics["free_ram"] = int(hit.group(1))
        break
    return {
        "raw": text,
        "level": level,
        "tag": tag,
        "text": message,
        "metrics": metrics,
    }


def encode_command(request, encoding):
    text = request["text"]
    payload = bytes.fromhex(text) if request.get("hex") else text.encode(encoding)
    if not payload or len(payload) > 4096:
        raise ValueError("单次发送范围为 1 至 4096 字节")
    endings = {"none": b"", "CR": b"\r", "LF": b"\n", "CRLF": b"\r\n"}
    return payload + endings[request.get("ending", "none")]


def serve_commands(reader, encoding):
    # 仅处理桌面端主动提交的发送请求，标准输入关闭表示宿主已退出。
    pending = b""
    while True:
        chunk = os.read(sys.stdin.fileno(), 8192)
        if not chunk:
            os._exit(0)
        pending += chunk
        while b"\n" in pending:
            raw, pending = pending.split(b"\n", 1)
            request = {}
            try:
                request = json.loads(raw)
                payload = encode_command(request, encoding)
                sent = reader.write(payload)
                if sent != len(payload):
                    raise OSError(f"只发送了 {sent}/{len(payload)} 字节")
                emit({"type": "sent", "id": request["id"], "bytes": sent})
            except (KeyError, OSError, ValueError, TypeError) as exc:
                emit({"type": "sent", "id": request.get("id"), "error": str(exc)})


def import_log(path, encoding):
    rows = deque(maxlen=4000)
    with open(path, "rb") as source:
        for line in iter(lambda: source.readline(65536), b""):
            if len(line) == 65536:
                raise ValueError("单行过长，不是可读文本日志")
            line = line.decode(encoding, errors="replace").strip()
            if not line or line.startswith(("# device log export ", "# port=", "# file=")) or re.match(r"^# [0-9-]+T.* port=", line):
                continue
            stamp = re.match(r"^\[(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\] (.*)$", line)
            rows.append((stamp[1], stamp[2]) if stamp else ("", line))
    for stamp, text in rows:
        emit({"type": "frame", "time": stamp, **classify(text)})


def start_parent_watchdog(interval: float = 1.0) -> None:
    """被 App 托管时监视父进程：父进程退出则本进程自杀，避免串口被残留进程独占。

    仅作为兜底（App 崩溃 / kill -9 / 引擎先于 dispose 退出）；正常关闭时 App 会
    先主动 kill 本进程。用 os._exit 而非 sys.exit，确保不触发 finally 中的 emit
    （此时 stdout 管道可能已断开）与串口 close（由内核回收 fd 即可）。
    """
    parent = os.getppid()

    def watch() -> None:
        if IS_WINDOWS:
            # Windows 的父 PID 不会随父进程退出改变。宿主退出时 stdin 管道关闭。
            while os.read(sys.stdin.fileno(), 1):
                pass
            os._exit(0)
        while True:
            time.sleep(interval)
            if os.getppid() != parent:
                diag(f"父进程 {parent} 已退出，桥接器自动退出")
                os._exit(0)

    thread = threading.Thread(target=watch, name="parent-watchdog", daemon=True)
    thread.start()


def _flash_partitions(data):
    table = data[_PARTITION_TABLE:_PARTITION_TABLE + 0xc00]
    parts = []
    for pos in range(0, len(table) - 31, 32):
        record = table[pos:pos + 32]
        if record[:2] == b'\xeb\xeb':
            if not parts or hashlib.md5(table[:pos]).digest() != record[16:]:
                raise ValueError('分区表 MD5 校验失败')
            return sorted(parts, key=lambda item: item['offset'])
        if record[:2] != b'\xaa\x50':
            break
        kind, sub = record[2:4]
        start = int.from_bytes(record[4:8], 'little')
        size = int.from_bytes(record[8:12], 'little')
        if (not size or start < 0x9000 or start % (0x10000 if kind == 0 else 0x1000)
                or start + size > len(data)
                or any(start < p['offset'] + p['size'] and start + size > p['offset'] for p in parts)):
            raise ValueError('分区重叠、未对齐或超出读取范围')
        name = record[12:28].split(b'\0', 1)[0].decode('utf-8', 'replace')
        parts.append(dict(name=name or hex(start), offset=start, size=size, kind=kind, sub=sub))
    raise ValueError('未找到带校验的标准 0x8000 分区表，可能是自定义布局、空白或加密数据')


def _ota_target(data, parts, warnings):
    slots = {p['sub'] - 16: p for p in parts if p['kind'] == 0 and 16 <= p['sub'] < 32}
    factory = next((p for p in parts if (p['kind'], p['sub']) == (0, 0)), None)
    otadata = next((p for p in parts if (p['kind'], p['sub']) == (1, 0)), None)
    if not otadata:
        return factory or slots.get(0)
    if otadata['size'] < 8192 or sorted(slots) != list(range(len(slots))):
        warnings.append('OTA 数据区过小或槽位编号不连续，无法推断启动分区')
        return None
    valid = []
    erased = True
    for offset in (otadata['offset'], otadata['offset'] + 4096):
        row = data[offset:offset+32]
        if row == b'\xff' * 32:
            continue
        erased = False
        seq = int.from_bytes(row[:4], 'little')
        state = int.from_bytes(row[24:28], 'little')
        if (seq in (0, 0xffffffff) or state not in (0, 1, 2, 0xffffffff)
                or binascii.crc32(row[:4], 0xffffffff) != int.from_bytes(row[28:], 'little')):
            warnings.append(f'OTA 记录 {offset:#x} 已失效或未通过 CRC 校验')
            continue
        valid.append((seq, state))
    if erased:
        return factory or slots.get(0)
    if not valid or not slots:
        return None
    seq, state = max(valid)
    if state in (0, 1):
        warnings.append('OTA 镜像尚未确认，可能回滚')
    return slots[(seq - 1) % len(slots)]


def _compare_flash(data, parts, reference):
    info = firmware_info(str(reference))
    if not info['ok']:
        # 完整读回文件可能只保留 ota_1，不能套用待烧录整包的 ota_0 要求。
        path = Path(reference)
        if path.stat().st_size != len(data) or len(data) < 0x9000:
            return {'error': info['error']}
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        return dict(name=path.name, size=len(data), sha256=digest,
                    matches=['整包'] if hashlib.sha256(data).hexdigest() == digest else [])
    size = info['size']
    candidates = [('整包', 0, len(data))] if info['image_type'] == 'merged' else [
        (p['name'], p['offset'], p['size']) for p in parts if p['kind'] == 0]
    if not candidates:
        return {'error': '没有可验证的应用分区'}
    matches = [name for name, start, capacity in candidates if size <= capacity
               and hashlib.sha256(memoryview(data)[start:start+size]).hexdigest() == info['sha256']]
    return dict(name=info['name'], size=size, sha256=info['sha256'], matches=matches)


def inspect_flash(data, reference=None, chip=''):
    warnings = []
    result = dict(size=len(data), sha256=hashlib.sha256(data).hexdigest(), parts=[],
                  chip=chip, target='', bootOk=False, tableOk=False, warnings=warnings)
    expected = FLASH_CHIPS.get(chip, (None,))[0]
    try:
        start = next((n for n in (0, 0x1000, 0x2000) if data[n:n+1] == b'\xe9'), 0)
        boot_id = _check_image(data, start, _PARTITION_TABLE, application=False)
        required = 0x1000 if boot_id in (0, 2) else 0x2000 if boot_id in (18, 23, 28, 32) else 0
        if start != required or boot_id not in FLASH_CHIP_ID_NAME or (expected is not None and boot_id != expected):
            raise ValueError('引导程序地址或芯片型号不匹配')
        result.update(bootOk=True, chip=chip or FLASH_CHIP_ID_NAME[boot_id], bootOffset=start)
        expected = boot_id
    except ValueError as exc:
        warnings.append(f'无法验证引导程序（{exc}），请核对镜像、地址和 Flash 加密状态')
    try:
        parts = _flash_partitions(data)
    except ValueError as exc:
        warnings.append(str(exc))
    else:
        result.update(tableOk=True, parts=parts)
        target = _ota_target(data, parts, warnings)
        if target:
            result.update(target=target['name'], targetOffset=target['offset'])
        else:
            warnings.append('无法推断启动目标，请核对应用分区和 OTA 数据')
        for part in parts:
            if part['kind'] != 0:
                continue
            offset = part['offset']
            part['target'] = part is target
            part['valid'] = False
            if data[offset:offset+32] == b'\xff'*32:
                part['status'] = '镜像头空白'
            else:
                try:
                    chip_id, end = _image_bounds(data, offset, offset + part['size'], application=True)
                    if expected is not None and chip_id != expected:
                        raise ValueError('芯片不匹配')
                    part.update(valid=True, status='镜像有效', imageSize=end-offset,
                                sha256=hashlib.sha256(memoryview(data)[offset:end]).hexdigest())
                    if end-offset >= 176:
                        def field(start, length):
                            return data[offset+start:offset+start+length].split(b'\0', 1)[0].decode('utf-8', 'replace').strip()
                        part.update(version=field(48, 32), project=field(80, 32),
                                    built=(field(128, 16)+' '+field(112, 16)).strip(), idf=field(144, 32))
                except ValueError as exc:
                    part['status'] = str(exc)
            if not part['valid'] and (part is target or part['status'] != '镜像头空白'):
                warnings.append(f"{part['name']} · {part['status']}")
    if reference:
        try:
            result['comparison'] = _compare_flash(data, result['parts'], reference)
        except OSError:
            result['comparison'] = {'error': '对比文件已移除或无法读取，请重新选择'}
    return result


def diagnose_flash(port, baud, snapshot, offline, reference, *, rom=False):
    source = Path(offline or snapshot)
    chip = mac = ''
    if not offline:
        base = _resolve_esptool()
        if not port or not base:
            raise ValueError('请先选择串口并配置 esptool')
        if source.exists() or source.is_symlink():
            raise ValueError('临时文件已存在，取消读取')
        command = base + ['--port', port, '--baud', str(baud)]
        if rom:
            command.append('--no-stub')
        command.extend([_esptool_subcommand(base, 'read-flash'), '0', 'ALL', str(source)])
        last = -1
        expected = None
        # 只保留最后的错误上下文，避免整段输出、MAC 与进度刷屏。
        errors = deque(maxlen=5)
        last_detail = ''
        with _tool_process(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
            for raw in _esptool_lines(proc.stdout):
                line = _TERMINAL_ESCAPE.sub(b'', raw).decode('utf-8', 'replace').strip()
                if match := re.search(r'Chip (?:type:\s*|is )(ESP[\w-]+)', line, re.I):
                    chip = FLASH_CHIP_ARG_NAME.get(_flash_chip_arg_from_name(match[1]), match[1])
                if match := re.search(r'\bMAC\s*:\s*((?:[\da-f]{2}:){5}[\da-f]{2})\b', line, re.I):
                    mac = match[1].lower()
                if match := re.search(r'Detected flash size:\s*(\d+)\s*([KM])B', line, re.I):
                    expected = int(match[1]) * (1024 if match[2].upper() == 'K' else 1048576)
                if not line or re.search(r'\bMAC\s*:', line, re.I):
                    continue
                if re.search(r'error|failed|exception|timed? out|timeout|denied|invalid|corrupt|mismatch', line, re.I):
                    errors.append(line[:400])
                    continue
                if match := re.search(r'(\d{1,3})(?:\.\d+)?\s*%', line):
                    pct = int(match[1])
                    if last < pct <= 100:
                        emit({'type': 'read_progress', 'percent': pct})
                        last = pct
                    continue
                if re.match(r'Hard resetting|Resetting|Reading |For troubleshooting|Detected flash size:', line, re.I):
                    continue
                if errors:
                    errors.append(line[:400])
                elif last >= 0:
                    last_detail = line[:400]
            code = proc.wait()
            if _flash_cancelled.is_set():
                raise ValueError('已取消读取')
            if code:
                progress = f'，进度 {last}%' if last >= 0 else ''
                detail = '\n'.join(errors) or last_detail or '未返回错误详情，请检查串口连接和下载权限'
                raise ValueError(f'读取失败（{baud} 波特{progress}，esptool 退出码 {code}）\n{detail}')
        if not expected or source.stat().st_size != expected:
            raise ValueError('读取长度与检测容量不符或未识别容量，已放弃不完整的快照')
    if not source.is_file() or not 0x9000 <= source.stat().st_size <= 128 * 1024 * 1024:
        raise ValueError('请选择从地址 0 开始的完整 Flash 备份（最大 128 MiB）')
    data = source.read_bytes()
    if offline and (len(data) & (len(data) - 1) or
                    (data[32:36] == _APP_MAGIC and not _has_flash_layout(data))):
        raise ValueError('请选择完整 Flash 备份，不能使用应用镜像或截断的文件')
    result = inspect_flash(data, reference, chip)
    result.update(mac=mac, offline=bool(offline), source=source.name if offline else port)
    if not offline:
        result.update(rom=rom, baud=baud)
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description="设备日志桥接器（输出 JSON 行）")
    ap.add_argument("--probe-baud", action="store_true", help="只读探测常用波特率")
    ap.add_argument("--list", action="store_true", help="列出可用串口并退出")
    ap.add_argument("--scan", action="store_true", help="扫描 USB 设备树与串口详情并退出")
    ap.add_argument("--check-env", action="store_true", help="检测运行所需环境（Python / pyserial / esptool）并退出")
    ap.add_argument("-p", "--port", help="串口路径（macOS: /dev/cu.*；Windows: COMx）")
    ap.add_argument("-b", "--baud", type=int, default=115200, help="波特率，默认 115200")
    # 固件烧录
    ap.add_argument("--firmware-info", metavar="FILE", help="解析固件镜像信息并退出")
    ap.add_argument("--detect-chip", action="store_true", help="读取连接设备的芯片型号并退出")
    ap.add_argument("--device-info", action="store_true", help="读取设备信息（芯片/Flash/MAC/SFDP/安全配置）并退出")
    ap.add_argument("--expected-hash", help="核对解析时的固件摘要")
    ap.add_argument("--flash", metavar="FILE", help="烧录固件到指定地址（配合 --address）")
    ap.add_argument("--address", help="烧录起始地址，如 0x10000（必须显式指定）")
    ap.add_argument("--erase-first", action="store_true", help="烧录前先整片擦除 Flash（erase_flash）")
    ap.add_argument("--erase", action="store_true", help="仅擦除整片 Flash（erase_flash），不写入固件")
    ap.add_argument("--yes", action="store_true", help="确认真正写入/擦除；不加则只预演")
    ap.add_argument("--skip-chip-check", action="store_true", help="跳过芯片型号校验（危险）")
    # 由 App 托管启动时开启父进程守护；手动命令行调试时不加，避免误杀。
    ap.add_argument("--managed", action="store_true", help="由宿主 App 托管：父进程退出时本进程自杀")
    # 默认清洗上电噪声（控制字符 / 非法 UTF-8 字节）；--raw 保留原始字节便于调试。
    ap.add_argument("--raw", action="store_true", help="不清洗，保留原始字节（含控制字符与替换符）")
    ap.add_argument("--bits", type=int, choices=[5, 6, 7, 8], default=8)
    ap.add_argument("--parity", choices=["N", "E", "O"], default="N")
    ap.add_argument("--stops", type=int, choices=[1, 2], default=1)
    ap.add_argument("--flow", choices=["none", "software", "hardware"], default="none")
    ap.add_argument("--encoding", choices=["utf-8", "gbk"], default="utf-8")
    ap.add_argument("--import-log")
    ap.add_argument("--commands", action="store_true")
    source = ap.add_mutually_exclusive_group()
    source.add_argument("--read-snapshot")
    source.add_argument("--offline-flash")
    source.add_argument("--compare-stdin", action="store_true")
    ap.add_argument("--rom-read", action="store_true", help="仅在读取快照时使用 ROM 小块读取")
    ap.add_argument("--reference")
    args = ap.parse_args()
    if args.rom_read and not args.read_snapshot:
        ap.error('--rom-read 仅可用于读取设备快照')
    if args.compare_stdin:
        if not args.reference:
            ap.error('请选择要比对的固件')
        # 复用内存中的快照，不打开串口，也不把已清理的 Flash 再次写入磁盘。
        data = sys.stdin.buffer.read(128 * 1024 * 1024 + 1)
        if not 0x9000 <= len(data) <= 128 * 1024 * 1024:
            emit({'type': 'error', 'message': '快照长度无效'})
            return 1
        info = inspect_flash(data, args.reference)
        emit({'type': 'comparison', 'sha256': info['sha256'], 'comparison': info['comparison']})
        return 0
    if args.import_log:
        try:
            import_log(args.import_log, args.encoding)
            return 0
        except (OSError, ValueError) as exc:
            emit({"type": "error", "message": str(exc)})
            return 1

    if args.managed and (args.flash or args.erase or args.read_snapshot):
        if not IS_WINDOWS:
            # 避免信号处理器在主线程持锁启动工具时等待同一把锁。
            signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=_cancel_flash, daemon=True).start())
        threading.Thread(target=_watch_flash_input, name="flash-cancel", daemon=True).start()
    elif args.managed and not args.probe_baud and not (IS_WINDOWS and args.commands):
        start_parent_watchdog()

    if args.read_snapshot or args.offline_flash:
        try:
            report = diagnose_flash(args.port, args.baud, args.read_snapshot, args.offline_flash,
                                    args.reference, rom=args.rom_read)
            emit({'type': 'diagnostics', **report})
            return 0
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            emit({'type': 'error', 'message': str(exc)})
            return 1

    if args.check_env:
        emit(check_environment())
        return 0

    if args.firmware_info:
        emit({"type": "firmware_info", **firmware_info(args.firmware_info)})
        return 0

    if args.detect_chip:
        if not args.port:
            emit({"type": "chip_info", "ok": False, "error": "请先选择串口 (-p)"})
            return 2
        emit({"type": "chip_info", **detect_chip(args.port, args.baud)})
        return 0

    if args.device_info:
        emit({"type": "device_info", **device_info(args.port, args.baud)})
        return 0

    if args.erase:
        if not args.port:
            emit({"type": "flash_error", "op": "erase", "message": "请先选择串口 (-p)"})
            return 2
        result = run_erase(args.port, args.baud, args.yes, args.skip_chip_check)
        return 0 if result.get("ok") else 1

    if args.flash:
        if not args.port:
            emit({"type": "flash_error", "op": "flash", "message": "请先选择串口 (-p)"})
            return 2
        result = run_flash(
            args.flash, args.port, args.baud, args.address,
            args.yes, args.skip_chip_check, args.erase_first, args.expected_hash,
        )
        return 0 if result.get("ok") else 1

    if args.list:
        if IS_WINDOWS and not HAS_PYSERIAL:
            emit({
                "type": "error",
                "message": "Windows 需要 pyserial，请先执行: pip install pyserial",
            })
            return 2
        emit(port_inventory())
        return 0

    if args.probe_baud:
        if not args.port or args.port not in hardware_ports() or not 1 <= args.baud <= 4000000:
            emit({"type": "baud", "error": "串口不可用或波特率无效，请重新扫描。"})
            return 2
        try:
            reader = SerialReader(args.port, args.baud, args.bits, args.parity, args.stops)
            cancel = threading.Event()
            if args.managed:
                # 关闭宿主的 stdin 管道即取消，让 finally 负责还原串口设置。
                def wait_for_cancel():
                    try:
                        os.read(sys.stdin.fileno(), 1)
                    finally:
                        cancel.set()
                threading.Thread(target=wait_for_cancel, daemon=True).start()
            emit({"type": "baud", **probe_baud(reader, args.encoding, cancel)})
            return 0
        except (OSError, ValueError, RuntimeError) as exc:
            emit({"type": "baud", "error": f"无法探测波特率，请检查串口连接和占用情况。{exc}"})
            return 1

    if args.scan:
        if IS_WINDOWS and not HAS_PYSERIAL:
            emit({
                "type": "error",
                "message": "Windows 需要 pyserial，请先执行: pip install pyserial",
            })
            return 2
        emit({"type": "scan", **scan_devices()})
        return 0

    if IS_WINDOWS and not HAS_PYSERIAL:
        emit({
            "type": "error",
            "message": "Windows 需要 pyserial，请先执行: pip install pyserial",
        })
        return 2

    port = args.port or (hardware_ports()[0] if hardware_ports() else None)
    if not port:
        emit({"type": "error", "message": "未发现硬件串口，请检查驱动或重新插拔设备"})
        return 2
    # COMx 不是文件路径，Windows 下跳过 exists 检查。
    if not IS_WINDOWS and not os.path.exists(port):
        emit({"type": "error", "message": f"串口不存在: {port}"})
        return 2

    reader = SerialReader(port, args.baud, args.bits, args.parity, args.stops, args.flow)
    try:
        reader.open()
    except Exception as exc:  # noqa: BLE001 - 不同后端异常类型不同
        emit({"type": "error", "message": f"无法打开 {port}: {exc}"})
        return 3

    emit({"type": "status", "running": True, "port": port, "baud": args.baud})
    if args.commands:
        threading.Thread(target=serve_commands, args=(reader, args.encoding), daemon=True).start()
    seq = 0
    pending = b""
    started = time.monotonic()

    def flush_line(data: bytes) -> None:
        nonlocal seq
        if not data:
            return
        # 默认剔除上电瞬间的控制字符与非法字节；--raw 时保留原始解码结果。
        if args.raw:
            raw = data.decode("utf-8", errors="replace").strip("\r\n")
        else:
            raw = sanitize_text(data if args.encoding == "utf-8" else data.decode("gbk", errors="replace").encode())
        # noiseHex 基于同一份原始字节，把噪声可视化为 [XX]，供 UI 切换显示。
        noise_hex = noise_to_hex(data)
        if not raw and not noise_hex:
            return
        # 保留非文本帧供历史、导出和 HEX 视图使用，避免把整段字节当成日志正文。
        seq += 1
        frame = classify(raw) if raw else {
            "raw": noise_hex, "text": "收到非文本数据，可在「显示选项」查看原始字节",
            "level": "debug", "tag": "串口", "metrics": {}, "noiseBytes": len(data),
        }
        frame["noiseHex"] = noise_hex
        frame["bytesHex"] = data.hex(" ").upper()
        frame.update({
            "type": "frame",
            "seq": seq,
            "time": datetime.datetime.now().strftime("%H:%M:%S.%f")[:-3],
        })
        emit(frame)

    try:
        while True:
            chunk = reader.read(4096)
            if not chunk:
                if pending:
                    flush_line(pending)
                    pending = b""
                continue
            emit({"type": "rx", "bytes": len(chunk)})
            pending += chunk
            while b"\n" in pending or b"\r" in pending:
                positions = [x for x in (pending.find(b"\n"), pending.find(b"\r")) if x >= 0]
                idx = min(positions)
                separator = pending[idx : idx + 1]
                raw = pending[:idx]
                pending = pending[idx + 1 :]
                # CRLF 视作一个分隔符：\r 后紧跟 \n 时吞掉多余的 \n
                if separator == b"\r" and pending.startswith(b"\n"):
                    pending = pending[1:]
                flush_line(raw)
            # 常规文本等到换行或读超时再解析，避免按 USB 数据块切断 JSON 和中文。
            # 无换行的长流仍需限制内存，尾部未解码的字节留到下一块。
            if len(pending) >= 8192 or (len(pending) >= 512 and not pending.strip(b"\x00\x80")):
                decoder = codecs.getincrementaldecoder(args.encoding)(errors="replace")
                decoder.decode(pending, final=False)
                tail, _ = decoder.getstate()
                flush_line(pending[:len(pending) - len(tail)])
                pending = tail
            if time.monotonic() - started > 86400:  # 单会话上限 24 小时
                break
    except KeyboardInterrupt:
        pass
    except OSError as exc:
        emit({"type": "error", "message": f"读取中断: {exc}"})
        return 4
    finally:
        flush_line(pending)
        try:
            reader.close()
        except Exception as exc:  # noqa: BLE001 - 关闭失败不应掩盖主流程
            diag(f"关闭串口失败: {exc}")
        emit({"type": "status", "running": False, "port": port, "baud": args.baud})
    return 0


if __name__ == "__main__":
    sys.exit(main())

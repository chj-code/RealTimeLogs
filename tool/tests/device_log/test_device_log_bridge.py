import hashlib
import struct
import os
import sys
from pathlib import Path
import unittest
import tempfile
import subprocess
import time
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import device_log_bridge as bridge


def image(app, chip=5):
    head = bytearray(24)
    head[:4] = bytes([0xe9, 1, 2, 0x20])
    head[12], head[23] = chip, 1
    payload = bytearray(256)
    if app:
        payload[:4] = bytes.fromhex('3254cdab')
        payload[16:23] = b'1.2.3.4'
    checksum = 0xef
    for byte in payload:
        checksum ^= byte
    head += struct.pack('<II', 0x3c000020, len(payload)) + payload + bytes(15) + bytes([checksum])
    return head + hashlib.sha256(head).digest()


def merged_image(chip=5):
    data = bytearray(b'\xff' * 0x10000)
    start = 0x1000 if chip == 0 else 0
    boot = image(False, chip)
    data[start:start+len(boot)] = boot
    part = struct.pack('<HBBII16sI', 0x50aa, 0, 16, 0x10000, 0x1f0000, b'app0', 0)
    data[0x8000:0x8040] = part + b'\xeb\xeb' + b'\xff'*14 + hashlib.md5(part).digest()
    return data + image(True, chip)


class SerialCommunicationTests(unittest.TestCase):
    def test_stable_ids_require_unique_usb_serial(self):
        def info(port, sn):
            return SimpleNamespace(device=port, vid=0x1234, pid=0x5678, serial_number=sn)
        items = [info('COM1', 'ABC'), info('COM2', ''), info('COM3', 'dup'), info('COM4', 'dup')]
        first = bridge.port_identities(items)
        self.assertEqual(list(first), ['COM1'])
        self.assertEqual(first['COM1'], bridge.port_identities([info('COM9', 'ABC')])['COM9'])

    def test_probe_reads_only_and_closes(self):
        reader = Mock(baud=115200)
        reader.set_baud.side_effect = lambda rate: setattr(reader, 'baud', rate)
        reader.read.side_effect = lambda size: (b'I (12345) sensor: temperature=25.0\r\n'
            if reader.baud == 57600 else bytes(range(32)))
        self.assertEqual(bridge.probe_baud(reader, 'utf-8')['baud'], 57600)
        reader.open.assert_called_once()
        reader.close.assert_called_once()
        reader.write.assert_not_called()

    def test_no_guess_for_silence_noise_or_ambiguous_text(self):
        for sample in [b'', b'\x00\xff' * 90, b'A' * 64, b'OK', b'hello device 123 testing output\n']:
            reader = Mock(baud=123456)
            reader.read.return_value = sample
            result = bridge.probe_baud(reader, 'utf-8')
            self.assertNotIn('baud', result)
            self.assertTrue(result['error'])
            reader.close.assert_called_once()

    @unittest.skipIf(os.name == 'nt', 'POSIX 虚拟串口')
    def test_open_preserves_immediate_boot_message(self):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        configure = bridge.termios.tcsetattr
        def on_configured(*args):
            configure(*args)
            os.write(master, b'boot ready\n')
            self.assertTrue(bridge.select.select([slave], [], [], 1)[0])
        reader = bridge.SerialReader(os.ttyname(slave), 115200)
        with patch.object(bridge.termios, 'tcsetattr', side_effect=on_configured):
            reader.open()
        self.addCleanup(reader.close)
        self.assertEqual(reader.read(), b'boot ready\n')

    @unittest.skipIf(os.name == 'nt', 'POSIX 虚拟串口')
    def test_posix_probe_switches_speed_and_restores_port(self):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        original = bridge.termios.tcgetattr(slave)
        stop = bridge.threading.Event()

        def writer():
            while not stop.wait(.03):
                rate = bridge.termios.tcgetattr(slave)[4]
                os.write(master, b'INFO: sensor ready, temperature = 23.7 degrees\n'
                         if rate == bridge.termios.B57600 else bytes(64))

        thread = bridge.threading.Thread(target=writer)
        thread.start()
        try:
            reader = bridge.SerialReader(os.ttyname(slave), 115200)
            self.assertEqual(bridge.probe_baud(reader, 'utf-8'), {'baud': 57600})
            restored = bridge.termios.tcgetattr(slave)
            # macOS 切回规范模式后，内核可置位 PENDIN（待处理输入状态）。
            for state in (original, restored):
                state[3] &= ~getattr(bridge.termios, 'PENDIN', 0)
            self.assertEqual(restored, original)
        finally:
            stop.set()
            thread.join()

    def test_windows_probe_reuses_handle_without_writes(self):
        driver = Mock()
        handle = driver.Serial.return_value
        handle.read.side_effect = lambda size: (b'Sensor temperature = 25.0 degrees\n'
            if handle.baudrate == 9600 else bytes(100))
        with patch.object(bridge, 'IS_WINDOWS', True), patch.object(bridge, 'HAS_PYSERIAL', True), \
                patch.object(bridge, 'serial', driver):
            result = bridge.probe_baud(bridge.SerialReader('COM2', 115200), 'utf-8')
        self.assertEqual(result, {'baud': 9600})
        driver.Serial.assert_called_once()
        handle.reset_input_buffer.assert_called()
        handle.write.assert_not_called()
        handle.close.assert_called_once()

    def test_probe_cancel_restores_port_without_next_rate(self):
        reader = Mock(baud=115200)
        cancel = bridge.threading.Event()
        reader.read.side_effect = lambda size: cancel.set() or b''
        self.assertEqual(bridge.probe_baud(reader, 'utf-8', cancel), {'cancelled': True})
        reader.close.assert_called_once()
        reader.set_baud.assert_not_called()

    def test_probe_disconnect_releases_port(self):
        reader = Mock(baud=115200)
        reader.read.side_effect = OSError('disconnect')
        with self.assertRaises(OSError):
            bridge.probe_baud(reader, 'utf-8')
        reader.close.assert_called_once()


class EspToolTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="ESP 工具 ")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        env = patch.dict(os.environ, {"HOME": temp.name, "USERPROFILE": temp.name,
            "IDF_TOOLS_PATH": str(self.home / ".espressif"), "IDF_PYTHON_ENV_PATH": "",
            "FAC_ESPTOOL_PATH": "", "FAC_ESPTOOL_VERSION": "", "PATH": ""})
        env.start()
        self.addCleanup(env.stop)
        module = patch("importlib.util.find_spec", return_value=None)
        module.start()
        self.addCleanup(module.stop)

    def tool(self, folder, version):
        script = self.home / folder / "esptool.py"
        script.parent.mkdir(parents=True, exist_ok=True)
        script.write_text("import sys\nassert sys.argv[1:]==['version']\nprint(" + repr(version) + ")", encoding="utf-8")
        return script

    def test_idf_discovery_without_shell_path(self):
        bin_dir = "Scripts" if os.name == "nt" else "bin"
        path = self.tool(f".espressif/tools/python/v6.1.1/venv/{bin_dir}", "esptool v5.7.0")
        result = bridge.check_environment()["esptool"]
        self.assertTrue(result["ok"])
        self.assertEqual(result["path"], str(path))
        self.assertEqual(result["version"], "5.7.0")

    def test_explicit_path_is_authoritative(self):
        self.tool(".espressif/python_env/idf5.0_py3.12_env/bin", "esptool v5.7.0")
        custom = self.tool("other venv", "esptool.py v4.8.1")
        os.environ["FAC_ESPTOOL_PATH"] = str(custom)
        result = bridge.check_environment()["esptool"]
        self.assertEqual(result["version"], "4.8.1")
        self.assertEqual(result["path"], str(custom))
        self.assertEqual(bridge._resolve_esptool(), [sys.executable, str(custom)])
        self.assertEqual(bridge._esptool_ops(bridge._resolve_esptool()), ("erase_flash","write_flash"))
        os.environ["FAC_ESPTOOL_VERSION"] = "5.7.0"
        self.assertIsNone(bridge._resolve_esptool())
        custom.unlink()
        self.assertFalse(bridge.check_environment()["esptool"]["ok"])

    def test_broken_candidate_does_not_hide_a_valid_tool(self):
        bad = self.tool("broken", "esptool is missing")
        good = self.tool("working", "esptool v5.2.1")
        os.environ["PATH"] = os.pathsep.join([str(bad.parent), str(good.parent)])
        self.assertEqual(bridge.check_environment()["esptool"]["path"], str(good))

    def test_windows_idf_scripts(self):
        path = self.home / ".espressif/python_env/idf5.4_py3.12_env/Scripts/esptool.exe"
        path.parent.mkdir(parents=True)
        path.touch()
        with patch.object(bridge, "IS_WINDOWS", True), patch.object(bridge.subprocess, "run",
                return_value=SimpleNamespace(returncode=0,stdout="esptool v5.3.0",stderr="")) as run:
            self.assertEqual(bridge.check_environment()["esptool"]["path"], str(path))
            self.assertEqual(run.call_args.args[0], [str(path), "version"])


class SerialTests(unittest.TestCase):
    def test_multibyte_log_split_on_read_boundary(self):
        for encoding in ('utf-8', 'gbk'):
            text = 'I (42) wifi: {"data":"' + 'x' * 510 + '测试"}'
            payload = text.encode(encoding)
            cut = payload.index('测'.encode(encoding)) + 1
            self.assertGreaterEqual(cut, 512)
            with patch.object(bridge.os.path, 'exists', return_value=True), \
                    patch.object(bridge, 'SerialReader') as reader, patch.object(bridge, 'emit') as emit, \
                    patch.object(sys, 'argv', ['bridge', '-p', 'FAKE_PORT', '--encoding', encoding]):
                reader.return_value.read.side_effect = [payload[:cut], payload[cut:] + b'\n', KeyboardInterrupt()]
                bridge.main()
            frames = [c.args[0] for c in emit.call_args_list if c.args[0]['type'] == 'frame']
            self.assertEqual([f['raw'] for f in frames], [text])
            self.assertEqual(frames[0]['bytesHex'], payload.hex(' ').upper())

    def test_failed_chip_probe_cannot_authorize_erase(self):
        with patch.object(bridge, '_resolve_esptool', return_value=[sys.executable, '-c',
                'import sys;print("Chip type: ESP32-C3");sys.exit(1)']), \
                patch.object(bridge, '_esptool_subcommand', return_value='chip-id'), \
                patch.object(bridge, '_stream_esptool') as writer, patch.object(bridge, 'emit'):
            result = bridge.run_erase('FAKE_PORT', 115200, True)
            writer.assert_not_called()
            self.assertFalse(result['ok'])

    def test_replaced_firmware_cannot_reach_erase_or_write(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(bridge, 'emit'), \
                patch.object(bridge, '_resolve_esptool', return_value=['fake']), \
                patch.object(bridge, '_esptool_ops', return_value=('erase-flash', 'write-flash')):
            file = Path(folder) / 'image.bin'
            original = merged_image()
            digest = hashlib.sha256(original).hexdigest()
            def detect(*args):
                file.write_bytes(b'changed during chip probe')
                return {'ok':True,'chip_id':5,'chip_arg':'esp32c3'}
            file.write_bytes(original)
            with patch.object(bridge, 'detect_chip', detect), patch.object(bridge, '_stream_esptool') as writer:
                result = bridge.run_flash(str(file), 'FAKE_PORT', 460800, '0x0', True,
                                          erase_first=True, expected_hash=digest)
                writer.assert_not_called()
                self.assertFalse(result['ok'])
            def write(cmd, *args, **kwargs):
                if 'erase-flash' in cmd:
                    file.write_bytes(b'changed during erase')
                else:
                    self.assertEqual(Path(cmd[-1]).read_bytes(), original)
                return {'ok':True}
            file.write_bytes(original)
            with patch.object(bridge, 'detect_chip', return_value={'ok':True,'chip_id':5,'chip_arg':'esp32c3'}), \
                    patch.object(bridge, '_stream_esptool', write):
                self.assertTrue(bridge.run_flash(str(file), 'FAKE_PORT', 460800, '0x0', True,
                                                erase_first=True, expected_hash=digest)['ok'])

    def test_managed_flash_cancel_stops_active_tool(self):
        with tempfile.TemporaryDirectory() as folder:
            tool = Path(folder) / 'esptool.py'
            image = Path(folder) / 'image.bin'
            image.write_bytes(merged_image())
            tool.write_text("""import sys, time
from pathlib import Path
if sys.argv[1:] == ['version']:
    print('esptool v5.7.0')
elif 'FAKE_PORT' in sys.argv and sys.argv[-1] == 'chip-id':
    print('Chip type: ESP32-C3')
elif 'FAKE_PORT' in sys.argv and 'erase-flash' in sys.argv:
    Path(__file__).with_suffix('.start').touch()
    time.sleep(1)
    Path(__file__).with_suffix('.late').touch()
else:
    Path(__file__).with_suffix('.write').touch()
""", encoding='utf-8')
            with subprocess.Popen([sys.executable, bridge.__file__, '--managed', '--flash', str(image),
                    '--address', '0x0', '-p', 'FAKE_PORT', '--yes', '--erase-first'],
                    env={**os.environ, 'FAC_ESPTOOL_PATH':str(tool), 'FAC_ESPTOOL_VERSION':'5.7.0'},
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                for _ in range(150):
                    if tool.with_suffix('.start').exists() or proc.poll() is not None:
                        break
                    time.sleep(.03)
                proc.stdin.close()
                self.assertTrue(tool.with_suffix('.start').exists())
                self.assertNotEqual(proc.wait(timeout=6), 0)
                time.sleep(1.1)
                self.assertFalse(tool.with_suffix('.late').exists())
                self.assertFalse(tool.with_suffix('.write').exists())

    def test_noise_is_not_presented_as_a_text_log(self):
        data = bytes.fromhex("80 00 80 00 80 80 80 80") * 64
        with patch.object(bridge.os.path, 'exists', return_value=True), \
                patch.object(bridge, 'SerialReader') as reader, patch.object(bridge, 'emit') as emit, \
                patch.object(sys, 'argv', ['bridge', '-p', 'FAKE_PORT', '-b', '921600']):
            reader.return_value.read.side_effect = [data, b'boot: ready\n', KeyboardInterrupt()]
            bridge.main()
        frames = [call.args[0] for call in emit.call_args_list if call.args[0]['type'] == 'frame']
        self.assertEqual(len(frames), 2)
        self.assertNotIn('80 00', frames[0]['text'])
        self.assertEqual(frames[0]['noiseBytes'], len(data))
        self.assertEqual(frames[0]['bytesHex'], data.hex(' ').upper())
        self.assertEqual(frames[0]['raw'], frames[0]['noiseHex'])
        self.assertEqual(frames[1]['text'], 'ready')
        self.assertFalse(frames[1].get('noiseBytes'))


    @unittest.skipIf(os.name == "nt", "termios only")
    def test_disconnect_is_not_a_timeout(self):
        reader = bridge.SerialReader("/dev/cu.test", 115200)
        reader._handle = (123, None)
        with patch("select.select", return_value=([], [], [])):
            self.assertEqual(reader.read(), b"")
        with patch("select.select", return_value=([123], [], [])), patch("os.read", return_value=b""):
            with self.assertRaises(OSError):
                reader.read()

    def test_esptool_stream_progress(self):
        # esptool 5 uses unparenthesized decimals and rich bars, v4 used (NN %).
        output = (
            "Compressed 1772832 bytes to 1025951...\r\n"
            "Writing at 0x00012901      1.6% 16.00kB/1001.91kB [1s]\r"
            "Writing at 0x0001f59d ╸    \x1b[32m3.2%\x1b[0m 32.00kB/1001.91kB [2s]\r"
            "Writing at 0x00040658 ━━━ 11.2% 112.00kB/1001.91kB [10s]\n"
            "Writing at 0x00070000... ( 54 %)\n"
            "Compression ratio (78 %)\n"
            "Writing at 0x00080000 101.3%\n"
            "Writing at 0x001b0000 ━━━ 100.0% 1001.91kB/1001.91kB"
        )
        command = [sys.executable, '-c', f'import sys; sys.stdout.buffer.write({output.encode()!r})']
        with patch.object(bridge, 'emit') as emit:
            self.assertTrue(bridge._stream_esptool(command, 'flash')['ok'])
        frames = [c.args[0] for c in emit.call_args_list]
        lines = [f for f in frames if f['type'] == 'flash_output']
        self.assertEqual([f['percent'] for f in lines], [None, 1.6, 3.2, 11.2, 54, None, None, 100])
        self.assertNotIn('\x1b', lines[2]['line'])
        self.assertEqual(frames[-1]['type'], 'flash_done')

    def test_blank_header_is_a_boot_error(self):
        frame = bridge.classify('invalid header: 0xffffffff')
        self.assertEqual((frame['level'], frame['tag']), ('error', 'Boot'))

    def test_colorized_idf(self):
        line = bridge.sanitize_text(b"\x1b[31mE (123) wifi: failed\x1b[0m")
        frame = bridge.classify(line)
        self.assertEqual((frame["level"], frame["tag"], frame["text"]), ("error", "wifi", "failed"))

    def test_merged_and_application_images_are_not_interchangeable(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(bridge, 'detect_chip') as detect, patch.object(bridge, 'emit'):
            path = Path(folder) / 'unlabelled.bin'
            for chip in (0, 5):
                path.write_bytes(merged_image(chip))
                info = bridge.firmware_info(path)
                self.assertEqual(info['image_type'], 'merged')
                self.assertEqual(info['app_offset'], '0x10000')
                self.assertEqual(info['version'], '1.2.3.4')
                self.assertFalse(bridge.run_flash(path, 'COM12', 115200, '0x10000', True)['ok'])
                self.assertFalse(bridge.run_flash(path, 'COM12', 115200, '0x0', True, skip_check=True)['ok'])
            path = Path(folder) / 'FULL_0x0.bin'
            path.write_bytes(image(True))
            self.assertEqual(bridge.firmware_info(path)['image_type'], 'app')
            for address, erase in [('0x0', False), ('0x10000', True)]:
                self.assertFalse(bridge.run_flash(path, 'COM12', 115200, address, True, erase_first=erase)['ok'])
            detect.assert_not_called()

    def test_bad_merged_image_is_rejected_before_device_access(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(bridge, 'detect_chip') as detect, patch.object(bridge, 'emit'):
            path = Path(folder) / 'full.bin'
            for index in (0, 0x8008, 0x803f, 0x1000c, -1):
                data = merged_image()
                data[index] ^= 1
                path.write_bytes(data)
                self.assertFalse(bridge.firmware_info(path)['ok'], index)
            for data in [image(False), merged_image()[:-128], merged_image()[:0x10000]+image(True, 0)]:
                path.write_bytes(data)
                self.assertFalse(bridge.run_flash(path, 'COM12', 115200, '0x0', True)['ok'])
            detect.assert_not_called()

    def test_header_fields_and_flash_bounds(self):
        with tempfile.NamedTemporaryFile(delete=False) as f:
            f.write(image(True))
        self.addCleanup(os.unlink, f.name)
        info = bridge.firmware_info(f.name)
        self.assertEqual((info["flash_mb"], info["flash_mhz"]), (4, 40))
        with patch.object(bridge, "detect_chip") as detect, patch.object(bridge, "emit"):
            for addr in ["-1", "0xffffffff", "0x400000", "0x10001"]:
                self.assertFalse(bridge.run_flash(f.name, "COM12", 115200, addr, False)["ok"])
            detect.assert_not_called()

    def test_preflight_hash_and_erase_preview(self):
        with tempfile.NamedTemporaryFile(delete=False) as f:
            f.write(merged_image(0))
        self.addCleanup(os.unlink, f.name)
        with patch.object(bridge, "detect_chip", return_value={"ok":True, "chip_id":0, "chip_arg":"esp32"}), \
             patch.object(bridge, "_resolve_esptool", return_value=["esptool"]), \
             patch.object(bridge, "_esptool_ops", return_value=("erase-flash", "write-flash")), \
             patch.object(bridge, "_stream_esptool") as write, patch.object(bridge, "emit") as emit:
            self.assertTrue(bridge.run_flash(f.name, "COM12", 921600, "0x0", False, erase_first=True)["preview"])
            preview = emit.call_args.args[0]
            self.assertEqual(len(preview["commands"]), 2)
            self.assertEqual(preview["baud"], 921600)
            cmd = preview["commands"][-1]
            self.assertEqual(cmd[cmd.index("--baud") + 1], "921600")
            self.assertEqual(preview["commands"][-1][-2], "0x0")
            self.assertEqual(preview["image_type"], "merged")
            with open(f.name, "ab") as target:
                target.write(b"changed")
            self.assertFalse(bridge.run_flash(f.name, "COM12", 115200, "0x0", True, expected_hash=preview["sha256"])["ok"])
            write.assert_not_called()

    def test_send_formats(self):
        self.assertEqual(bridge.encode_command({"text":"你好", "ending":"CRLF"}, "gbk"), "你好\r\n".encode("gbk"))
        self.assertEqual(bridge.encode_command({"text":"00 ff", "hex":True}, "utf-8"), bytes([0,255]))
        with self.assertRaises(ValueError):
            bridge.encode_command({"text":"abc", "hex":True}, "utf-8")

    def test_windows_port_kind_uses_driver_metadata(self):
        def port(name, description, hwid, vid=None, pid=None):
            return SimpleNamespace(device=name, description=description, hwid=hwid,
                                   vid=vid, pid=pid, serial_number=None)
        ports = Mock()
        ports.comports.return_value = [
            port('COM1', 'Communications Port', 'ACPI\\PNP0501'),
            port('COM3', '标准蓝牙串行链路', 'BTHENUM\\123'),
            port('COM12', 'USB Serial', 'USB VID:PID=1A86:7523', 0x1a86, 0x7523),
        ]
        with patch.multiple(bridge, IS_WINDOWS=True, HAS_PYSERIAL=True, serial_ports=ports):
            scan = bridge.scan_devices()
            self.assertEqual(scan['usable_ports'], ['COM12'])
            self.assertEqual([d['port'] for d in scan['devices']], ['COM12'])
            self.assertIn('蓝牙', next(p['kind'] for p in scan['ports'] if p['path'] == 'COM3'))
            self.assertNotIn('dext', scan['devices'][0]['driver'])
            inventory = bridge.port_inventory()['ports']
            self.assertEqual(inventory[0], 'COM12')
            self.assertCountEqual(inventory, ['COM1', 'COM3', 'COM12'])

    def test_sfdp_read_passes_address_and_byte_count(self):
        with patch.object(bridge, '_resolve_esptool', return_value=['fake']), \
                patch.object(bridge, 'detect_chip', return_value={'ok':True}), \
                patch.object(bridge, '_esptool_subcommand', side_effect=lambda base, cmd: cmd), \
                patch.object(bridge.subprocess, 'run', return_value=SimpleNamespace(
                    returncode=0, stdout='Flash memory SFDP[0..3]: 0x53 0x46 0x44 0x50', stderr='')) as run:
            info = bridge.device_info('COM12')
            cmd = next(c.args[0] for c in run.call_args_list if 'read-flash-sfdp' in c.args[0])
            self.assertEqual(cmd[-3:], ['read-flash-sfdp', '0', '4'])
            self.assertIn('0x53', info['items']['sfdp']['raw'])

    def test_device_info_esptool_security_formats(self):
        with patch.object(bridge, '_resolve_esptool', return_value=['fake']), \
                patch.object(bridge, 'detect_chip', return_value={'ok':True}), \
                patch.object(bridge, '_run_esptool_read') as read:
            for line, state in [('Flash Encryption: Enabled', 'enabled'),
                                ('Flash Encryption: Disabled', 'disabled'),
                                ('Flash encryption is enabled', 'enabled'),
                                ('Flash encryption is disabled', 'disabled')]:
                read.return_value = (True, 'Secure Boot: Disabled\n' + line)
                info = bridge.device_info('COM12')
                self.assertEqual(info['security']['flashEncryption'], state)
                self.assertEqual(bool(info['warnings']), state == 'enabled')

    def test_windows_com(self):
        port = SimpleNamespace(device="COM12", vid=0x1a86, pid=0x7523, description="中文串口")
        ports = Mock()
        ports.comports.return_value = [port]
        serial = Mock()
        serial.Serial.return_value.read.return_value = "你好".encode()
        with patch.multiple(bridge, IS_WINDOWS=True, HAS_PYSERIAL=True, serial_ports=ports, serial=serial):
            self.assertEqual(bridge.scan_devices()["usable_ports"], ["COM12"])
            reader = bridge.SerialReader("COM12", 115200)
            reader.open()
            self.assertEqual(serial.Serial.call_args.kwargs["port"], "COM12")
            self.assertEqual(reader.read().decode(), "你好")
            reader.close()
            serial.Serial.return_value.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()

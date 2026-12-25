import sys
import binascii
import io
import hashlib
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import device_log_bridge as b
from test_device_log_bridge import image


def snapshot():
    raw = bytearray(b'\xff' * 0x100000)
    boot = image(False)
    raw[:len(boot)] = boot
    table = b''.join(struct.pack('<HBBII16sI', 0x50aa, kind, sub, addr, size, label, 0)
                     for kind, sub, addr, size, label in [
                         (1, 0, 0xd000, 0x2000, b'otadata'),
                         (0, 16, 0x10000, 0x60000, b'ota_0'),
                         (0, 17, 0x70000, 0x60000, b'ota_1')])
    raw[0x8000:0x8080] = table + b'\xeb\xeb' + b'\xff' * 14 + hashlib.md5(table).digest()
    for n, seq in enumerate((1, 2)):
        record = struct.pack('<I20sII', seq, b'', 2, binascii.crc32(struct.pack('<I', seq), 0xffffffff))
        raw[0xd000+n*4096:0xd020+n*4096] = record
    app = bytearray(image(True))
    app[80:85] = b'Board'
    app[144:148] = b'v5.4'
    app[-33] = 0xef
    for byte in app[32:288]:
        app[-33] ^= byte
    app[-32:] = hashlib.sha256(app[:-32]).digest()
    raw[0x70000:0x70000+len(app)] = app
    return raw, bytes(app)


class DeviceDiagnosticsTests(unittest.TestCase):
    def test_partition_and_ota_with_corrupt_copy(self):
        data, app = snapshot()
        result = b.inspect_flash(data)
        self.assertEqual(result['target'], 'ota_1')
        self.assertTrue(result['bootOk'])
        self.assertTrue(result['tableOk'])
        self.assertEqual(result['parts'][2]['version'], '1.2.3.4')
        self.assertEqual(result['parts'][2]['project'], 'Board')
        self.assertEqual(result['parts'][2]['idf'], 'v5.4')
        self.assertEqual(result['parts'][2]['imageSize'], len(app))
        data[0xe01c] ^= 1
        self.assertEqual(b.inspect_flash(data)['target'], 'ota_0')
        data[0xd018] = 3
        self.assertFalse(b.inspect_flash(data)['target'])

    def test_blank_boot_bad_app_and_partition_integrity(self):
        raw, _ = snapshot()
        raw[:512] = b'\xff'*512
        raw[0x70060] ^= 1
        result = b.inspect_flash(raw)
        self.assertFalse(result['bootOk'])
        self.assertFalse(result['parts'][2]['valid'])
        self.assertTrue(result['warnings'])
        raw[0x8005] ^= 1
        result = b.inspect_flash(raw)
        self.assertFalse(result['tableOk'])
        self.assertFalse(result['target'])
        self.assertFalse(result['parts'])

    def test_reject_overlap_even_with_valid_digest(self):
        raw, _ = snapshot()
        raw[0x8044:0x8048] = (0x10000).to_bytes(4,'little')
        raw[0x8070:0x8080] = hashlib.md5(raw[0x8000:0x8060]).digest()
        self.assertFalse(b.inspect_flash(raw)['tableOk'])

    def test_compare_exact_bytes_in_all_app_slots_and_full_image(self):
        raw, app = snapshot()
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder)/'local.bin'
            file.write_bytes(app)
            result = b.inspect_flash(raw, reference=file)
            self.assertEqual(result['comparison']['matches'], ['ota_1'])
            file.write_bytes(image(True))
            self.assertEqual(b.inspect_flash(raw, reference=file)['comparison']['matches'], [])
            file.write_bytes(raw)
            self.assertEqual(b.inspect_flash(raw, reference=file)['comparison']['matches'], ['整包'])
            file.write_bytes(b'junk')
            self.assertIn('error', b.inspect_flash(raw, reference=file)['comparison'])

    def test_hash_does_not_replace_segment_checksum(self):
        raw, app = snapshot()
        bad = bytearray(app)
        bad[-33] ^= 1
        bad[-32:] = hashlib.sha256(bad[:-32]).digest()
        raw[0x70000:0x70000+len(bad)] = bad
        slot = b.inspect_flash(raw)['parts'][2]
        self.assertFalse(slot['valid'])
        self.assertIn('校验和', slot['status'])
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder)/'app.bin'
            file.write_bytes(bad)
            self.assertFalse(b.firmware_info(str(file))['ok'])

    def test_wrong_image_roles_do_not_pass(self):
        raw, app = snapshot()
        boot = image(False)
        raw[0x70000:0x70000+len(boot)] = boot
        raw[:len(app)] = app
        result = b.inspect_flash(raw)
        self.assertFalse(result['bootOk'])
        self.assertFalse(result['parts'][2]['valid'])
        self.assertIn('应用', result['parts'][2]['status'])

    def test_wrong_boot_full_dump_can_be_reopened(self):
        raw, app = snapshot()
        raw[:len(app)] = app
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder)/'bad_boot.bin'
            file.write_bytes(raw)
            result = b.diagnose_flash('', 460800, None, file, None)
            self.assertFalse(result['bootOk'])
            self.assertTrue(result['tableOk'])
            self.assertEqual(result['target'], 'ota_1')
            self.assertFalse(b.firmware_info(str(file))['ok'])

    def test_missing_reference_keeps_snapshot(self):
        with tempfile.TemporaryDirectory() as folder:
            result = b.inspect_flash(snapshot()[0], reference=Path(folder)/'gone.bin')
            self.assertEqual(result['target'], 'ota_1')
            self.assertIn('error', result['comparison'])

    def test_offline_rejects_partial_flash_and_padded_app(self):
        raw, app = snapshot()
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder)/'partial.bin'
            for invalid in (raw[:-1], app.ljust(len(raw), b'\xff')):
                file.write_bytes(invalid)
                with self.assertRaisesRegex(ValueError, '完整 Flash'):
                    b.diagnose_flash('', 460800, None, file, None)

    def test_rom_read_is_explicit_and_never_retries(self):
        with tempfile.TemporaryDirectory() as folder, \
                patch.object(b, '_resolve_esptool', return_value=['esptool']), \
                patch.object(b, '_esptool_subcommand', return_value='read-flash'), \
                patch.object(b, '_tool_process') as process, patch.object(b, 'emit'):
            child = process.return_value.__enter__.return_value
            child.stdout = io.BytesIO(b'Corrupt data, expected 0x1000 bytes but received 0xff9 bytes.')
            child.wait.return_value = 2
            file = Path(folder)/'read.bin'
            with self.assertRaisesRegex(ValueError, 'Corrupt data'):
                b.diagnose_flash('FAKE_PORT',115200,file,None,None,rom=True)
            self.assertEqual(process.call_args.args[0], ['esptool','--port','FAKE_PORT',
                             '--baud','115200','--no-stub','read-flash','0','ALL',str(file)])
            process.assert_called_once()

    def test_link_error_preserves_cause_and_does_not_blame_firmware(self):
        for output, reason in [
            (b'Invalid head of packet (0xBD): Possible serial noise or corruption.', 'Invalid head of packet (0xBD)'),
            (b'', '未返回错误详情'),
        ]:
            child = MagicMock()
            child.stdout = io.BytesIO(b'Detected flash size: 4MB\rReading 12.5%\r' + output)
            child.wait.return_value = 2
            with tempfile.TemporaryDirectory() as folder, \
                    patch.object(b, '_resolve_esptool', return_value=['esptool']), \
                    patch.object(b, '_esptool_subcommand', return_value='read-flash'), \
                    patch.object(b, '_tool_process') as process, patch.object(b, 'emit'):
                process.return_value.__enter__.return_value = child
                with self.assertRaises(ValueError) as error:
                    b.diagnose_flash('FAKE_PORT', 460800, Path(folder)/'dump.bin', None, None)
                self.assertIn(reason, str(error.exception))
                self.assertNotIn('Detected flash size', str(error.exception))
                self.assertIn('12%', str(error.exception))
                process.assert_called_once()

    def test_offline_does_not_start_tool(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(b, '_resolve_esptool', side_effect=AssertionError):
            file = Path(folder)/'backup.bin'
            file.write_bytes(snapshot()[0])
            result = b.diagnose_flash('', 460800, None, file, None)
            self.assertEqual(result['target'], 'ota_1')
            self.assertTrue(result['offline'])


if __name__ == '__main__':
    unittest.main()

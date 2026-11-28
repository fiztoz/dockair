import runpy
import struct
import tempfile
import unittest
from pathlib import Path


builder = runpy.run_path(str(Path(__file__).with_name("build-image.py")))
validate_vmexec = builder["validate_vmexec"]


class ImagePolicyTests(unittest.TestCase):
    def test_regular_guest_readahead_and_diagnostic_are_independent(self):
        tags = builder["build_tags"]
        self.assertEqual(tags(False, None), ["-tags=dockair_init_readahead_16"])
        self.assertEqual(tags(False, "kernel"), [])
        self.assertEqual(tags(False, "16"), ["-tags=dockair_init_readahead_16"])
        self.assertEqual(tags(True, None), ["-tags=dockair_startup_detail"])
        for mode in ("kernel", "16"):
            with self.assertRaises(ValueError):
                tags(True, mode)


def helper_elf(machine=183, kind=2, entry=0x401000, extra_segment=None):
    phnum = 1 + int(extra_segment is not None)
    offset = 64 + 56 * phnum
    header = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01", kind, machine,
                         1, entry, 64, 0, 0, 64, 56, phnum, 0, 0, 0)
    loads = struct.pack("<IIQQQQQQ", 1, 5, offset, 0x401000, 0, 4, 4, 4)
    contents = bytes(4)
    if extra_segment is not None:
        typ, payload = extra_segment
        loads += struct.pack("<IIQQQQQQ", typ, 4, offset + len(contents), 0, 0,
                             len(payload), len(payload), 1)
        contents += payload
    return header + loads + contents


class VmexecValidationTests(unittest.TestCase):
    def test_accepts_static_executable_and_self_relocating_static_pie(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "vmexec"
            for data in (helper_elf(), helper_elf(kind=3, extra_segment=(2, bytes(16)))):
                path.write_bytes(data)
                validate_vmexec(path)

    def test_rejects_an_unusable_helper_before_image_publication(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "vmexec"
            for description, data in [
                ("foreign architecture", helper_elf(machine=62)),
                ("relocatable object", helper_elf(kind=1)),
                ("entry outside executable segment", helper_elf(entry=123)),
                ("truncated executable", helper_elf()[:-1]),
                ("needs an interpreter", helper_elf(extra_segment=(3, b"/lib/ld.so\0"))),
                ("needs a library", helper_elf(kind=3, extra_segment=(2, struct.pack("<qQ", 1, 9)))),
            ]:
                with self.subTest(description):
                    path.write_bytes(data)
                    with self.assertRaises(ValueError):
                        validate_vmexec(path)

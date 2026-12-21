import json
import tempfile
import unittest
from pathlib import Path

from PIL import Image
from album import render


class StudioTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.data = json.loads(Path(__file__).with_name("example.json").read_text(encoding="utf-8"))
        self.brief = self.base / "story.json"
        self.pdf = self.base / "sample.pdf"

    def run_album(self):
        self.brief.write_text(json.dumps(self.data))
        render(self.brief, self.pdf)

    def test_demo_and_no_overwrite(self):
        self.run_album()
        self.assertTrue(self.pdf.read_bytes().startswith(b"%PDF"))
        with self.assertRaises(FileExistsError):
            self.run_album()

    def test_six_photos(self):
        for i in range(6):
            name = f"test-{i}.png"
            Image.new("RGBA", (42, 32), (40*i, 94, 145, 140)).save(self.base / name)
            self.data["photos"].append(name)
        self.run_album()
        self.assertGreaterEqual(self.pdf.read_bytes().count(b"/Subtype /Image"), 6)

    def test_reject_outside_path(self):
        self.data["photos"] = ["../photo.jpg"]
        with self.assertRaises(ValueError):
            self.run_album()
        self.assertFalse(self.pdf.exists())

    def test_long_text_does_not_clip(self):
        self.data["letters"][1]["zh"] = "信" * 200
        with self.assertRaises(ValueError):
            self.run_album()
        self.assertFalse(self.pdf.exists())

    def test_invalid_brief(self):
        self.data["letters"] = []
        with self.assertRaises(ValueError):
            self.run_album()

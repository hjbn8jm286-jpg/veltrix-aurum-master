"""AURUM IV Studio. Render a standalone keepsake from an approved local brief."""
import argparse
import json
import os
import random
from pathlib import Path

from PIL import Image, ImageOps
from reportlab.lib.colors import HexColor
from reportlab.lib.utils import ImageReader
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen.canvas import Canvas

W, H = 432, 612
INK, GOLD, CREAM = "#123D42", "#D99D50", "#FFF8EA"
FONT_DIR = Path("/System/Library/Fonts/Supplemental")


def fonts():
    pdfmetrics.registerFont(TTFont("Song", str(FONT_DIR / "Songti.ttc"), subfontIndex=2))
    for name, filename in [("Roman", "Georgia.ttf"), ("Italic", "Georgia Italic.ttf")]:
        pdfmetrics.registerFont(TTFont(name, str(FONT_DIR / filename)))


def photo(base, value):
    path = (base / value).resolve()
    if path.parent != base or path.suffix.lower() not in (".jpg", ".jpeg", ".png"):
        raise ValueError("Photos must be JPEG or PNG files next to the brief")
    with Image.open(path) as im:
        if im.width * im.height > 36000000:
            raise ValueError("Resize photos to 36 megapixels or less")
        im.thumbnail((1800, 1800))
        frame = ImageOps.exif_transpose(im).convert("RGBA")
        clean = Image.new("RGB", frame.size, CREAM)
        clean.paste(frame, mask=frame.getchannel("A"))
        return clean


def draw(c, data, photos):
    def rect(x, y, w, h, color):
        c.setFillColor(HexColor(color))
        c.rect(x, y, w, h, fill=1, stroke=0)

    def text(x, y, s, size=12, face="Roman", color=INK, width=356, center=False):
        if not isinstance(s, str) or not s.strip() or any(ord(ch) < 32 for ch in s):
            raise ValueError("Use nonempty single-line text")
        if any(ord(ch) not in pdfmetrics.getFont(face).face.charWidths for ch in s):
            raise ValueError("Unsupported character in " + s[:18])
        if pdfmetrics.stringWidth(s, face, size) > width:
            raise ValueError("Shorten this line: " + s[:24])
        c.setFont(face, size)
        c.setFillColor(HexColor(color))
        (c.drawCentredString if center else c.drawString)(x, y, s)

    def paragraph(y, s, face, size, step, color):
        line, lines = "", []
        for token in (list(s) if face == "Song" else s.split(" ")):
            candidate = line + (" " if face != "Song" and line else "") + token
            if pdfmetrics.stringWidth(candidate, face, size) > 350:
                lines.append(line)
                line = token
            else:
                line = candidate
        lines.append(line)
        if len(lines) > 4:
            raise ValueError("Shorten the note to four lines: " + s[:20])
        for i, line in enumerate(lines):
            text(38, y - i * step, line, size, face, color, 350)

    def harbour(bottom, height, night):
        rng = random.Random(1977 if night else 2026)
        c.saveState()
        c.translate(0, bottom)
        c.scale(1, height/240)
        rect(0, 0, W, 240, "#28505C" if night else "#F2BE87")
        c.setFillColor(HexColor("#FFF0BE"))
        c.circle(310 if night else 123, 174, 33, stroke=0, fill=1)
        for layer in range(2):
            x = -7
            while x < W:
                w, h = rng.randint(9, 29), rng.randint(18, 78 - layer*23)
                if 218 < x < 246 and not layer:
                    h = 112
                rect(x, 94, w, h, ["#547574", INK][layer])
                for a in range(x+3, x+w-2, 5):
                    for b in range(99, 90+h, 7):
                        if rng.random() < .23:
                            rect(a, b, 2, 3, "#FAD699")
                x += w + 1
        rect(0, 0, W, 95, "#133B45" if night else "#3A7777")
        for _ in range(190):
            rect(rng.randrange(426), rng.randrange(94), rng.randrange(2,19), .7,
                 rng.choice(["#68928B", "#97AEA0", "#F7BD7F"]))
        c.translate(85 if night else 227, 35)
        for yy, w, h, color in [(0,134,8,INK),(8,128,16,CREAM),(24,112,14,CREAM),
                                 (38,118,3,INK),(41,10,13,GOLD),(22,134,3,INK)]:
            rect((134-w)/2, yy, w, h, color)
        for k in range(11):
            for yy in (12,28):
                rect(14+k*10, yy, 6, 7, INK)
        c.restoreState()

    def mementos(page, bottom):
        c.saveState()
        c.translate(0, bottom)
        rect(0, 0, W, 236, INK if page == 1 else "#F4C68F")
        if page == 1:
            # The two halves of an open book and a ferry ticket as bookmark.
            c.translate(218, 116)
            c.rotate(-8)
            rect(-138, -89, 276, 177, "#AB6553")
            for side in (-1, 1):
                c.saveState()
                c.scale(side, 1)
                rect(0, -82, 129, 165, "#E3CA9C")
                rect(2, -76, 124, 159, CREAM)
                for j in range(14):
                    rect(17, 56-9*j, 77 if j in (3, 13) else 93, 1, "#E1CDAE")
                c.restoreState()
            c.translate(-41, -55)
            c.rotate(17)
            rect(2, -2, 146, 62, "#D6C7A5")
            rect(0, 0, 146, 62, "#F0AC68")
            for j in range(10):
                rect(104, j*6, 1, 3, INK)
            text(10, 42, "H A R B O U R", 8)
            text(10, 23, "Ferry Ticket", 13, "Italic")
            text(10, 9, "S I N G L E", 6)
            text(114, 24, "01", 16)
        else:
            # A pair of bowls, viewed from above.
            for x, y, angle in ((126, 134, -12), (304, 100, 18)):
                c.saveState()
                c.translate(x, y)
                for r, color in [(80, "#DE9964"), (76, CREAM), (69, INK),
                                 (65, CREAM), (60, "#C96C43")]:
                    c.setFillColor(HexColor(color))
                    c.circle(0, 0, r, stroke=0, fill=1)
                c.rotate(angle)
                for i in range(3):
                    c.rotate(120)
                    c.setFillColor(HexColor("#FFE7AC"))
                    c.ellipse(-18, 9, 17, 47, stroke=0, fill=1)
                    c.setFillColor(HexColor("#EFB677"))
                    c.circle(0, 28, 11, stroke=0, fill=1)
                    for j in range(3):
                        rect(23+j*5, 4+j*5, 4, 7, "#64946B")
                c.rotate(28)
                for dy in (53, 61):
                    rect(-77, dy, 165, 4, INK)
                    rect(55, dy, 4, 4, CREAM)
                c.restoreState()
        c.restoreState()

    def art(page, bottom, height, night):
        slots = {0:[0], 1:[1,2], 2:[3,4], 3:[5]}[page]
        imgs = [photos[i] for i in slots if i < len(photos)]
        if not imgs:
            if page in (1, 2):
                mementos(page, bottom)
            else:
                harbour(bottom, height, night)
            return
        w = (W-4*(len(imgs)-1))/len(imgs)
        for i, im in enumerate(imgs):
            cropped = ImageOps.fit(im, (int(w*3),height*3), method=Image.Resampling.LANCZOS)
            c.drawImage(ImageReader(cropped), i*(w+4), bottom, w, height)

    rect(0, 0, W, H, CREAM)
    text(216, 565, "A U R U M    I V     /     S T U D I O", 9, color=INK, center=True)
    text(216, 478, data["title"], 40, "Song", center=True)
    text(216, 433, data["subtitle"], 24, "Italic", center=True)
    art(0, 108, 262, False)
    text(216, 63, data["names"], 21, center=True)
    text(216, 32, data["date"], 10, center=True)
    c.showPage()
    for i, letter in enumerate(data["letters"]):
        rect(0, 0, W, H, CREAM if not i else INK)
        tone = INK if not i else CREAM
        art(i+1, 376, 236, not i)
        rect(38, 343, 37, 2, GOLD)
        text(38, 302, letter["from"], 24, "Italic", tone)
        paragraph(256, letter["zh"], "Song", 16, 25, tone)
        paragraph(140, letter["en"], "Roman", 12, 18, tone)
        text(38, 31, data["place"], 10, "Italic", tone, 296)
        text(370, 31, "0"+str(i+2), 10, "Roman", tone)
        c.showPage()
    rect(0, 0, W, H, INK)
    art(3, 0, 240, True)
    text(216, 520, data["date"], 12, "Roman", GOLD, center=True)
    text(216, 420, data["closing"], 22, "Song", CREAM, center=True)
    text(216, 385, data["closing_en"], 16, "Italic", CREAM, center=True)
    text(216, 280, data["names"], 13, "Roman", GOLD, center=True)
    c.showPage()


def render(brief, output):
    from io import BytesIO
    data = json.loads(brief.read_text(encoding="utf-8-sig"))
    if not isinstance(data["letters"], list) or len(data["letters"]) != 2:
        raise ValueError("Exactly two notes required")
    if not isinstance(data["photos"], list) or len(data["photos"]) > 6:
        raise ValueError("Use up to six photos")
    if output.suffix.lower() != ".pdf":
        raise ValueError("Output must be a PDF")
    fonts()
    photos = [photo(brief.resolve().parent, p) for p in data["photos"]]
    buf = BytesIO()
    c = Canvas(buf, pagesize=(W, H), pageCompression=1)
    c.setTitle("AURUM IV Studio | " + data["subtitle"])
    c.setAuthor("AURUM IV Studio")
    draw(c, data, photos)
    c.save()
    with output.open("xb") as f:
        f.write(buf.getvalue())


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("brief", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        render(args.brief, args.output)
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        parser.error(str(error))

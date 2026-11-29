"""Synthetic parcel photo for the receiving demo: a carton face carrying a lithium battery mark (UN3481).
Drawn here, not copied from anywhere. Output: ios/Dock/Resources/B01.jpg and app/public/data/B01.jpg."""
import random, sys
from PIL import Image, ImageDraw, ImageFont, ImageFilter
W, H = 1400, 1050
random.seed(7)
img = Image.new("RGB", (W, H), (40, 38, 36))
d = ImageDraw.Draw(img)
# carton face with a little shading and corrugation noise
bx = (90, 70, W - 90, H - 70)
for y in range(bx[1], bx[3]):
    t = (y - bx[1]) / (bx[3] - bx[1])
    d.line([(bx[0], y), (bx[2], y)], fill=(int(205 - 22 * t), int(160 - 20 * t), int(108 - 16 * t)))
px = img.load()
for _ in range(60000):
    x, y = random.randint(bx[0], bx[2] - 1), random.randint(bx[1], bx[3] - 1)
    r, g, b = px[x, y]; k = random.randint(-9, 9); px[x, y] = (r + k, g + k, b + k)
d.rectangle((bx[0], 300, bx[2], 372), fill=(214, 196, 150))          # packing tape
d.line([(bx[0], 300), (bx[2], 300)], fill=(190, 170, 125), width=2); d.line([(bx[0], 372), (bx[2], 372)], fill=(190, 170, 125), width=2)
def font(size, bold=True):
    for p in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf" if bold else "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
              "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf"):
        try: return ImageFont.truetype(p, size)
        except OSError: pass
    return ImageFont.load_default()
# the lithium battery mark: white rectangle, red hatched border, battery group symbol, UN number
mw, mh = 560, 500
mark = Image.new("RGB", (mw, mh), "white"); m = ImageDraw.Draw(mark)
for i in range(-mh, mw + mh, 44):
    m.polygon([(i, 0), (i + 22, 0), (i + 22 + mh, mh), (i + mh, mh)], fill=(214, 30, 36))
m.rectangle((34, 34, mw - 34, mh - 34), fill="white")
def cell(x, y, w, h, broken=False):
    m.rounded_rectangle((x, y, x + w, y + h), 8, outline="black", width=7)
    m.rectangle((x + w * 0.3, y - 16, x + w * 0.7, y), fill="black")
    if broken:
        m.polygon([(x + w * 0.55, y + 8), (x + w * 0.30, y + h * 0.5), (x + w * 0.55, y + h * 0.5), (x + w * 0.40, y + h - 8),
                   (x + w * 0.78, y + h * 0.42), (x + w * 0.52, y + h * 0.42)], fill="white", outline="black")
cell(120, 120, 70, 150); cell(205, 120, 70, 150); cell(290, 120, 70, 150, broken=True)
# flame beside the damaged cell
m.polygon([(410, 270), (385, 215), (405, 170), (415, 200), (440, 130), (470, 205), (480, 180), (495, 235), (470, 270)], fill="black")
m.text((mw / 2, 345), "UN3481", font=font(78), fill="black", anchor="mm")
m.text((mw / 2, 420), "+1 555 0100", font=font(34, False), fill="black", anchor="mm")
mark = mark.rotate(-2.0, expand=True, fillcolor=(196, 152, 102), resample=Image.BICUBIC)
img.paste(mark, (150, 430))
d.text((790, 520), "LITHIUM ION BATTERIES", font=font(32), fill=(30, 26, 22))
d.text((790, 568), "CONTAINED IN EQUIPMENT", font=font(32), fill=(30, 26, 22))
d.text((790, 650), "Handle with care. If damaged,", font=font(25, False), fill=(30, 26, 22))
d.text((790, 688), "do not load or transport.", font=font(25, False), fill=(30, 26, 22))
d.text((150, 150), "POWER TOOL KIT  ·  1 PC", font=font(44), fill=(30, 26, 22))
d.text((150, 215), "18 V cordless drill with battery", font=font(30, False), fill=(30, 26, 22))
img = img.filter(ImageFilter.GaussianBlur(0.6))
for out in sys.argv[1:] or ["ios/Dock/Resources/B01.jpg"]:
    img.save(out, quality=88)

"""Build local proof sheets from the actual quantized outputs. No exposure edits."""
import csv
from PIL import Image, ImageDraw, ImageFont, ImageCms
from render import OUT, NAMES, ROT

# Normalized crop centers in upright output coordinates.
SCENES = {
    "11BC26F1": ("Facade in split light", .42, .39),
    "428601AE": ("Window light", .47, .435),
    "556F6109": ("Sun through haze", .82, .405),
    "6B028B79": ("Room in shade", .60, .375),
    "CDC47F4B": ("Backlit rooftops", .54, .355),
    "CE0B0E0C": ("Concrete and sky", .44, .53),
}
INK, MUTED, ACCENT = "#f3f4f5", "#adb1b9", "#a0ded1"
BG = "#171819"
LABELS = ["G3.1 Character", "G4 Natural", "G4 Authentic", "G4 Cinema"]
ICC = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()


def label(draw, x, y, text, size, color=INK, bold=False):
    face = "segoeuib" if bold else "segoeui"
    try:
        font = ImageFont.truetype(face+".ttf", size)
    except OSError:
        font = ImageFont.load_default(size)
    draw.text((x, y), text, font=font, fill=color, anchor="lt")


def build(key, i, rows):
    title, x, y = SCENES[key]
    w, gap, pad = 720, 14, 46
    h = 960 if ROT[key] == 6 else 540
    sheet = Image.new("RGB", (4*w + 3*gap + 2*pad, h+674), BG)
    d = ImageDraw.Draw(sheet)
    label(d, pad, 34, "PURERAW   /   LAB      +      SIGNATURE 04", 22, ACCENT, True)
    label(d, pad, 80, f"{i:02}    {title}", 48, INK, True)
    label(d, sheet.width-505, 89, f"{key}     /     0 EV     /     sRGB", 27, MUTED)
    for j, name in enumerate(NAMES):
        left = pad+j*(w+gap)
        label(d, left, 174, LABELS[j], 30, INK, True)
        with Image.open(OUT/"renders"/f"{key}_{name}.png") as im:
            assert im.width*h == w*im.height
            sheet.paste(im.resize((w,h), Image.Resampling.LANCZOS), (left, 225))
            a, b = round(im.width*x)-w//2, round(im.height*y)-142
            sheet.paste(im.crop((a,b,a+w,b+284)), (left, 245+h))
        r = rows[(key, name)]
        label(d, left, h+558, "SLOPE   {:.2f}       SHADOW C   {:.4f}       ROOM   {:.1f}%".format(
            float(r["mid_slope"]),float(r["shadow_C"]),float(r["headroom_pct"])), 22, MUTED)
    label(d, pad, h+617, "Full frame above    /    1:1 detail below    /    Fixed white balance and exposure across each row", 22, ACCENT)
    sheet.save(OUT/f"{key}.png", compress_level=3, icc_profile=ICC)
    return sheet


def overview():
    rows = {(r["capture"], r["profile"]): r for r in csv.DictReader((OUT/"metrics.csv").open())}
    contact = Image.new("RGB", (2196, 2510), BG)
    d = ImageDraw.Draw(contact)
    label(d, 42, 32, "PURERAW   /   SIGNATURE 04", 26, ACCENT, True)
    label(d, 42, 83, "Six frames in available light", 48, INK, True)
    for j, name in enumerate(LABELS):
        label(d, 218+490*j, 176, name, 29, INK, True)
    for i, key in enumerate(ROT):
        sheet = build(key, i+1, rows)
        top = 235+i*372
        label(d, 42, top+152, key, 24, MUTED, True)
        h = 960 if ROT[key] == 6 else 540
        for j in range(4):
            x = 46+j*734
            im = sheet.crop((x,225,x+720,225+h))
            im.thumbnail((468,351), Image.Resampling.LANCZOS)
            contact.paste(im, (218+j*490+(468-im.width)//2, top))
    contact.save(OUT/"overview.jpg",quality=96,subsampling=0,icc_profile=ICC)


if __name__ == "__main__":
    overview()

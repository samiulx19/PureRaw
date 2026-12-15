"""Private four-column sheets, overview, anchor boxes and offline wipe."""
import csv
import json
from statistics import mean
from PIL import Image, ImageDraw, ImageOps, ImageCms
from io import BytesIO
from anchors_v2 import OUT, REGIONS as ANCHORS, save
from prepare import ROOT, ROT
from render_v2 import NAMES, REGIONS
from proof import SCENES, INK, ACCENT, MUTED, BG, label, ICC
from review import PAGE

LABELS = ["G3.1 Character", "G4 Authentic · v1", "G4 Authentic · v2", "G4 Natural"]


def anchors():
    page = Image.new("RGB",(1690,1450),BG)
    d = ImageDraw.Draw(page)
    label(d,42,36,"Reference photographs    /    measured regions",34,INK,True)
    for i,(stem,regions) in enumerate(ANCHORS.items()):
        x,y = 42+820*(i%2),110+663*(i//2)
        with Image.open(ROOT/"research/gen4_anchors"/(stem+".jpg")) as raw:
            im = ImageOps.exif_transpose(raw)
            im.thumbnail((776,560))
            if im.info.get("icc_profile"):
                im = ImageCms.profileToProfile(im,ImageCms.ImageCmsProfile(BytesIO(im.info["icc_profile"])),
                                               ImageCms.createProfile("sRGB"))
            page.paste(im,(x,y))
            for j,(a,b,c,e) in enumerate(regions.values(),1):
                box = (x+a*im.width,y+b*im.height,x+c*im.width,y+e*im.height)
                d.rectangle(box,outline=ACCENT,width=2)
                d.rectangle([box[0],box[1],box[0]+19,box[1]+22],fill=BG)
                label(d,box[0]+4,box[1]+2,str(j),15,INK,True)
        label(d,x,y+570,stem,19,ACCENT,True)
        label(d,x,y+600,"     ".join(f"{j}  {k.replace('_',' ')}" for j,k in enumerate(regions,1)),18,MUTED)
    page.save(OUT/"anchor_regions.jpg",quality=96,icc_profile=ICC)


def sheets(rows):
    overview = Image.new("RGB",(2200,2510),BG)
    draw = ImageDraw.Draw(overview)
    label(draw,42,38,"PURERAW LAB     /     SIGNATURE 04      +      PROTOTYPE 02",24,ACCENT,True)
    label(draw,42,87,"Authentic in available light",45,INK,True)
    for j,name in enumerate(LABELS):
        label(draw,220+490*j,175,name,29,ACCENT if j==2 else INK,True)
    for i,key in enumerate(ROT):
        title = SCENES[key][0]
        region = next(iter(REGIONS[key].values()))
        cx,cy = (region[0]+region[2])/2,(region[1]+region[3])/2
        top = 235+372*i
        label(draw,40,top+152,key,24,MUTED,True)
        h = 960 if ROT[key]==6 else 540
        sheet = Image.new("RGB",(3014,h+689),BG)
        d = ImageDraw.Draw(sheet)
        label(d,46,36,"PURERAW LAB     /     SIGNATURE 04      +      PROTOTYPE 02",22,ACCENT,True)
        label(d,46,84,f"{i+1:02}    {title}",44,INK,True)
        label(d,2490,88,f"{key}     /     0 EV     /     sRGB",27,MUTED)
        for j,name in enumerate(NAMES):
            x = 46+j*734
            label(d,x,171,LABELS[j],30,ACCENT if j==2 else INK,True)
            with Image.open(OUT/"renders"/f"{key}_{name}.png") as im:
                assert im.width*h == im.height*720
                full = im.resize((720,h),Image.Resampling.LANCZOS)
                sheet.paste(full,(x,223))
                full.thumbnail((468,351),Image.Resampling.LANCZOS)
                overview.paste(full,(220+j*490+(468-full.width)//2,top))
                a = min(im.width-720,max(0,round(cx*im.width)-360))
                b = min(im.height-284,max(0,round(cy*im.height)-142))
                sheet.paste(im.crop((a,b,a+720,b+284)),(x,243+h))
            r = next(r for r in rows if r["profile"]==name and r["capture"]==key)
            caption = "MID Y   {:.3f}       BLACK   {:.4f}%       ROOM   {:.1f}%".format(
                *[float(r[f]) for f in ("mid_Y","black_pct","headroom_pct")])
            label(d,x,h+561,caption,23,MUTED)
        label(d,46,h+624,"Full frame above    /    1:1 detail below    /    Mid Y measures output luminance for scene Y from 18% to 50%",22,ACCENT)
        sheet.save(OUT/f"{key}.png",compress_level=3,icc_profile=ICC)
    overview.save(OUT/"overview.jpg",quality=96,subsampling=0,icc_profile=ICC)


def viewer(rows):
    page = (PAGE.replace("SIGNATURE 04","SIGNATURE 04 · P02")
            .replace("el('b').value=2;", "el('a').value=1;el('b').value=2;")
            .replace("<th>Mid slope", "<th>Mid Y</th><th>Mid slope")
            .replace("fields=[f('mid_slope'", "fields=[f('mid_Y',3),f('mid_slope'")
            .replace("r.white_pixels,r.black_pixels", "r.white_pixels,f('black_pct',4)+'%'")
            .replace("Black counts all channels at 0.", "Black is the fraction with all channels at 0. Mid Y averages output Y for 18–50% scene Y.")
            .replace("</header>", '<a href="anchor_regions.jpg">Anchor regions</a></header>'))
    (OUT/"index.html").write_text(page.replace("DATA",json.dumps([SCENES,NAMES,LABELS,rows])),encoding="utf8")


if __name__ == "__main__":
    with (OUT/"metrics.csv").open() as f:
        rows = list(csv.DictReader(f))
    assert [(r["capture"],r["profile"]) for r in rows] == [(k,n) for k in ROT for n in NAMES]
    summary = []
    for name in NAMES:
        group = [r for r in rows if r["profile"]==name]
        s = dict(profile=name)
        for field in ("mid_Y","mid_slope","deep_Y","shadow_C","hue_abs_deg","headroom_pct","mean_dE_OK","black_pct"):
            s[field] = mean(float(r[field]) for r in group)
        for field in ("white_pixels","black_pixels","pixels"):
            s[field] = sum(int(r[field]) for r in group)
        summary.append(s)
    save("summary.csv",summary)
    anchors()
    viewer(rows)
    sheets(rows)

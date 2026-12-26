"""Render a common DNG with each packaged point transform and the Android baseline."""
from pathlib import Path
import json
import subprocess
import sys

from PIL import Image, ImageDraw

base = Path(__file__).resolve().parent
src = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else base/'samples/field-v092/1.dng'
if not src.is_relative_to(base) or not src.is_file():
    sys.exit("Supply a DNG inside this Android project or place 1.dng in samples/field-v092")
out = base/'out'
tables = base/'app/src/main/assets/looks'
grid = Image.new('RGB', (1060,1180), '#101113')
draw = ImageDraw.Draw(grid)
data = {}
order = ['G5_Street.g5lut','G5A_Authentic.g5lut','G5A_Natural.g5lut','G5A_Cinema.g5lut',
         'Authentic.g4lut','Natural.g4lut','Cinema.g4lut','Neutral.g31',
         'Documentary.g31','Classic.g31','Character.g31','Baseline']
for i, name in enumerate(order):
    dest = out/(name+'.jpg')
    cmd = [out/'neutral.exe',src,dest]
    if name != 'Baseline':
        cmd += ['--look',tables/name]
    data[name] = json.loads(subprocess.check_output(cmd))
    with Image.open(dest) as photo:
        photo.thumbnail((252,344))
        x,y = i%4*265,i//4*392
        label = name.replace('_',' ').replace('.g5lut','').replace('.g4lut',' · G4').replace('.g31',' · G3.1')
        draw.text((x+9,y+9),label,fill='#e1b870')
        grid.paste(photo,(x+6,y+36))
grid.save(out/'profile-comparison.jpg',quality=94)
(out/'profile-metrics.json').write_text(json.dumps(data,indent=2))

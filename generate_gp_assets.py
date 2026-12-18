#!/usr/bin/env python3
import argparse, io, subprocess
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont, ImageOps

p=argparse.ArgumentParser(description='Rakshak Field Play Store asset generator')
p.add_argument('--icon',default='rakshak_field_playstore_512.png')
p.add_argument('--output',default='GP Icons')
p.add_argument('--capture',choices=['phone','foldable','tablet7','tablet10','desktop','xr'])
p.add_argument('--serial',help='ADB device serial')
a=p.parse_args(); root=Path(a.output)
folders={'phone':'Phone Screenshots','foldable':'Foldable Screenshots','tablet7':'7-inch Tablet Screenshots','tablet10':'10-inch Tablet Screenshots','desktop':'Desktop Screenshots','xr':'XR Screenshots'}
for f in ['App Icon','Feature Graphic',*folders.values()]: (root/f).mkdir(parents=True,exist_ok=True)
def save(im,path,limit):
    im=im.convert('RGB'); im.save(path,optimize=True)
    if path.stat().st_size>limit:
        if 'App Icon' in str(path):
            im.quantize(colors=256).save(path,optimize=True)
        else:
            jpg=path.with_suffix('.jpg')
            for q in (95,90,85,75,60):
                im.save(jpg,quality=q,optimize=True)
                if jpg.stat().st_size<=limit: path.unlink(); return jpg
    if path.stat().st_size>limit: raise ValueError(f'File too large: {path}')
    return path
src=Image.open(a.icon).convert('RGBA'); bg=Image.new('RGBA',src.size,'#101E49'); bg.alpha_composite(src); icon=ImageOps.pad(bg.convert('RGB'),(512,512),color='#101E49')
save(icon,root/'App Icon/rakshak_field_512x512.png',1000000)
def font(size,bold=False):
    names=['DejaVuSans-Bold.ttf' if bold else 'DejaVuSans.ttf','arialbd.ttf' if bold else 'arial.ttf']
    for n in names:
        try:return ImageFont.truetype(n,size)
        except OSError:pass
    raise RuntimeError('Install DejaVu Sans or Arial fonts')
banner=Image.new('RGB',(1024,500)); d=ImageDraw.Draw(banner)
for x in range(1024):
    t=x/1023; d.line((x,0,x,500),fill=tuple(round(u+(v-u)*t) for u,v in zip((13,25,59),(37,72,145))))
for r in (160,200,240):d.ellipse((790-r,250-r,790+r,250+r),outline='#39558A',width=2)
d.rounded_rectangle((64,86,264,94),radius=4,fill='#FFAA19')
d.text((64,120),'Rakshak Field',font=font(56,True),fill='white')
d.text((66,207),'SMART QR PATROL',font=font(28,True),fill='#FFB52E')
d.text((66,265),'Verify. Patrol. Protect.',font=font(30),fill='white')
d.text((66,320),'GPS checkpoints  |  Incident reporting',font=font(20),fill='#C9D9F4')
banner.paste(icon.resize((300,300),Image.Resampling.LANCZOS),(660,100))
save(banner,root/'Feature Graphic/rakshak_field_1024x500.png',15000000)
if a.capture:
    adb=['adb']+(['-s',a.serial] if a.serial else [])
    subprocess.run(adb+['get-state'],check=True)
    screens=['login','site_join','active_patrol','qr_checkpoint','live_gps_map','incident_report']
    for i,s in enumerate(screens,1):
        answer=input(f'Open {s} on device. Enter=capture, s=skip, q=finish: ').strip().lower()
        if answer=='q':break
        if answer=='s':continue
        raw=subprocess.check_output(adb+['exec-out','screencap','-p'])
        im=Image.open(io.BytesIO(raw)); out=save(im,root/folders[a.capture]/f'{i:02d}_{s}.png',8000000)
        print(out,im.size)
lines=[]
for f in sorted(root.rglob('*')):
    if f.suffix.lower() not in ('.png','.jpg','.jpeg'):continue
    with Image.open(f) as im:
        w,h=im.size; n=f.stat().st_size; issues=[]
        if f.parent.name=='App Icon':
            if (w,h)!=(512,512) or n>1000000:issues.append('invalid icon size')
        elif f.parent.name=='Feature Graphic':
            if (w,h)!=(1024,500) or n>15000000:issues.append('invalid banner size')
        else:
            if n>8000000 or min(w,h)<320 or max(w,h)>3840 or max(w,h)>2*min(w,h):issues.append('check screenshot dimensions/size')
            if min(w,h)<1080 or abs(max(w,h)/min(w,h)-16/9)>0.02:issues.append('review promotional eligibility')
        lines.append(f'{f.relative_to(root)} | {w}x{h} | {n} bytes | '+('; '.join(issues) or 'basic checks passed'))
for folder in folders.values():
    count=sum(f.suffix.lower() in ('.png','.jpg','.jpeg') for f in (root/folder).iterdir())
    lines.append(f'{folder}: {count} screenshots'+(' (review count if submitting this category)' if not 2<=count<=8 else ''))
(root/'Asset_Validation_Report.txt').write_text('\n'.join(lines)+'\n',encoding='utf-8')
print('\n'.join(lines))

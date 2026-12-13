import sys, json
from PIL import Image, ImageDraw
# usage: draw_rois.py in.jpg rois.json out.png [scale]
im=Image.open(sys.argv[1]).convert('RGB'); rois=json.load(open(sys.argv[2])); sc=int(sys.argv[4]) if len(sys.argv)>4 else 3
im=im.resize((im.width*sc, im.height*sc), Image.NEAREST); d=ImageDraw.Draw(im)
for i,r in enumerate(rois):
    x=r.get('x',r.get('left')); y=r.get('y',r.get('top')); w=r.get('w',r.get('width')); h=r.get('h',r.get('height'))
    d.rectangle([x*sc,y*sc,(x+w)*sc-1,(y+h)*sc-1],outline=(255,0,0) if i%2==0 else (0,255,0),width=2)
    d.text((x*sc+2,(y+h)*sc+2),str(i),fill=(255,255,0))
im.save(sys.argv[3])

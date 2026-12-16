import sys
from PIL import Image
# rgb2png.py in.rgb width height out.png [scale] [bgr]
d=open(sys.argv[1],'rb').read(); w=int(sys.argv[2]); h=int(sys.argv[3]); sc=int(sys.argv[5]) if len(sys.argv)>5 else 6
im=Image.frombytes('RGB',(w,h),d)
if len(sys.argv)>6: r,g,b=im.split(); im=Image.merge('RGB',(b,g,r))
im.resize((w*sc,h*sc),Image.NEAREST).save(sys.argv[4])

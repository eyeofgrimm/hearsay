# Draws Hearsay's app icon (icon_1024.png) in the Grimm house colours.
# pip install cairocffi pillow, then: python3 tools/make_icon.py
# Turn it into AppIcon.icns with: python3 -c "from PIL import Image; Image.open('icon_1024.png').save('AppIcon.icns')"
import math, cairocffi as cairo
S=1024; X0,Y0,W=100,100,824
BLACK=(0x0b/255,)*3; WHITE=(0xf2/255,0xf0/255,0xea/255); RED=(0xe8/255,0,0x0b/255); RL=(1,0x4d/255,0x4d/255)
def squircle(c,x,y,w,n=5.0,steps=600):
    cx,cy,a=x+w/2,y+w/2,w/2
    for i in range(steps+1):
        t=2*math.pi*i/steps; co,si=math.cos(t),math.sin(t)
        px=cx+a*math.copysign(abs(co)**(2/n),co); py=cy+a*math.copysign(abs(si)**(2/n),si)
        (c.move_to if i==0 else c.line_to)(px,py)
    c.close_path()
surf=cairo.ImageSurface(cairo.FORMAT_ARGB32,S,S); c=cairo.Context(surf)
squircle(c,X0,Y0,W); c.set_source_rgb(*BLACK); c.fill_preserve(); c.clip()

cy=512; axisX=560
# waveform: square white bars flowing into the axis
bar_w,gap=30,18
heights=[90,200,330,250,150,280,190]
x=axisX-24-len(heights)*(bar_w+gap)+gap
for h in heights:
    c.rectangle(x,cy-h/2,bar_w,h); x+=bar_w+gap
c.set_source_rgb(*WHITE); c.fill()
# the axis: red, top to bottom of the body, thickened where the sound passes
c.rectangle(axisX-7,Y0,14,W); c.set_source_rgb(*RED); c.fill()
c.rectangle(axisX-20,cy-110,40,220); c.fill()
# text lines on the right
lx=axisX+48; lh=30
rows=[(-114,210),(-38,170),(38,196),(114,104)]
for dy,ln in rows:
    c.rectangle(lx,cy+dy-lh/2,ln,lh)
c.set_source_rgb(*WHITE); c.fill()
# cursor at the end of the last line
c.rectangle(lx+104+16,cy+114-lh/2-6,16,lh+12); c.set_source_rgb(*RL); c.fill()
surf.write_to_png('icon_1024.png'); print('ok')

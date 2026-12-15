import math, cairosvg
C=256
def ray(angle, length, w0, w1):
    a=math.radians(angle); ux,uy=math.cos(a),math.sin(a); px,py=-uy,ux
    r0=0
    p=[(C+ux*r0+px*w0/2, C+uy*r0+py*w0/2),
       (C+ux*length+px*w1/2, C+uy*length+py*w1/2),
       (C+ux*length-px*w1/2, C+uy*length-py*w1/2),
       (C+ux*r0-px*w0/2, C+uy*r0-py*w0/2)]
    d="M"+" L".join(f"{x:.1f},{y:.1f}" for x,y in p)+"Z"
    tip=f'<circle cx="{C+ux*length:.1f}" cy="{C+uy*length:.1f}" r="{w1/2:.1f}"/>'
    return f'<path d="{d}"/>'+tip
rays=[]
n=14
for i in range(n):
    ang=-90+(i+0.5)*360/n
    L=(176,150,164)[i%3]
    rays.append(ray(ang,L,46,24))
rays=''.join(rays)
def bar(x1,y1,x2,y2,w):
    return f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke-width="{w}" stroke-linecap="butt"/>'
svg=f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">
  <title>Claude Desktop VM for Proxmox</title>
  <defs>
    <clipPath id="left"><rect x="0" y="0" width="256" height="512"/></clipPath>
    <clipPath id="right"><rect x="256" y="0" width="256" height="512"/></clipPath>
  </defs>
  <rect width="512" height="512" rx="104" fill="#16161a"/>
  <g clip-path="url(#left)">
    <g stroke="#E57000">{bar(92,92,420,420,74)}{bar(92,420,420,92,74)}</g>
  </g>
  <g clip-path="url(#right)" fill="#D97757">{rays}<circle cx="256" cy="256" r="40"/></g>
  <line x1="256" y1="70" x2="256" y2="442" stroke="#16161a" stroke-width="26"/>
  <line x1="256" y1="84" x2="256" y2="428" stroke="#F4F1EA" stroke-width="8" stroke-linecap="round"/>
</svg>
'''
open('assets/logo.svg','w').write(svg)
cairosvg.svg2png(bytestring=svg.encode(), write_to='assets/logo.png', output_width=512, output_height=512)

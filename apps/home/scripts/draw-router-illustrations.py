#!/usr/bin/env python3
"""Original, decorative catalog illustrations (not reference photos or hardware identifiers)."""
from pathlib import Path
import math
res=Path(__file__).resolve().parents[1]/'android/app/src/main/res/drawable'
def artwork(name,shape,body,top,edge,accent,n=4,width=140,depth=30,detail='vents'):
    paths=[]
    def p(d,color):paths.append((d,color))
    def rect(x,y,w,h,c):p(f'M{x},{y} h{w} v{h} h-{w} Z',c)
    def capsule(x,y,w,h,c):p(f'M{x+w/2},{y} Q{x+w},{y} {x+w},{y+w/2} V{y+h-w/2} Q{x+w},{y+h} {x+w/2},{y+h} Q{x},{y+h} {x},{y+h-w/2} V{y+w/2} Q{x},{y} {x+w/2},{y} Z',c)
    p('M44,130 Q106,119 191,130 Q210,133 169,138 Q100,145 45,136 Q32,134 44,130 Z','#1A18253A')
    if shape in ('tower','tpupright','puck'):
        if shape=='tower':
            p('M73,125 L160,125 L173,130 L71,134 Q54,132 73,125 Z',edge)
            p('M79,18 Q125,11 150,18 L164,27 L165,118 Q164,126 152,129 L83,126 Q73,125 73,115 V31 Q73,21 79,18 Z',body)
            p('M79,19 Q111,11 148,18 L159,25 L145,32 L74,30 Z',top)
            p('M144,32 L163,25 V118 Q159,126 147,128 Z',edge)
            for x in range(82,145,10):rect(x,39,2,63,edge)
            rect(90,112,38,2,top);rect(110,119,4,2,accent)
        elif shape=='tpupright':
            p('M68,129 L164,129 L171,135 H60 Z',edge)
            p('M65,24 Q65,14 75,14 L152,14 L168,23 Q174,28 174,36 V116 Q174,125 164,128 L77,128 Q65,128 65,116 Z',edge)
            p('M75,18 Q81,16 91,16 H151 Q159,16 159,25 V116 Q159,123 150,123 H77 Q70,123 70,114 V28 Q70,20 75,18 Z',body)
            p('M164,29 V115 Q164,119 168,118 V35 Z',top);rect(80,30,4,73,edge)
            for i in range(6):rect(81,37+i*10,3,3,accent if i<2 else top)
            p('M98,23 H151 V27 H101 Z',top)
        else:
            p('M62,63 L150,48 Q173,47 189,63 L198,95 Q202,110 186,120 L91,132 Q64,132 47,112 L40,90 Q36,75 62,63 Z',body)
            p('M62,63 L150,48 Q174,47 189,63 L195,87 Q195,96 179,102 L91,114 Q60,115 43,94 Q35,77 62,63 Z',top)
            p('M49,110 Q68,131 91,129 L186,117 L194,110 L181,115 L90,126 Q64,126 49,110 Z',edge)
            for i in range(5):rect(72+i*13,121-i,8,2,edge)
            rect(117,115,3,3,accent)
    else:
        left=120-width/2;right=120+width/2
        y=82 if shape!='travel' else 70
        front=y+depth
        def antenna(x,bottom,delta,h,w):
            X=x+delta;Y=bottom-h
            p(f'M{x-w/2},{bottom} L{X-w*.48},{Y+4} Q{X-w*.4},{Y} {X},{Y} Q{X+w*.45},{Y} {X+w*.46},{Y+4} L{x+w/2},{bottom} Q{x},{bottom+4} {x-w/2},{bottom} Z',body)
            p(f'M{X-w*.42},{Y+5} L{X-w*.13},{Y+1} L{x-w*.1},{bottom-3} L{x-w*.43},{bottom} Z',top)
        if n:
            for i in range(n):
                xx=left+5+(width-10)*i/max(1,n-1)
                h=(55 if shape=='travel' else 67)+(i%2*4)
                antenna(xx,y+4,(-12 if i==0 else 12 if i==n-1 else (i-(n-1)/2)*1.5),h,12 if n<=4 else 9)
        if shape=='angular':
            p(f'M{left},{y+8} L{left+16},{y-6} L{right-16},{y-6} L{right},{y+8} L{right-2},{front+11} L{right-20},{front+20} H{left+20} L{left+2},{front+11} Z',body)
            p(f'M{left},{y+8} L{left+16},{y-6} L{right-16},{y-6} L{right},{y+8} L{right-22},{front+4} H{left+22} Z',top)
            p(f'M{left+14},{front+9} H{right-14} L{right-20},{front+20} H{left+20} Z',edge)
            p(f'M{left+28},{y+4} L{left+48},{front-2} H{right-48} L{right-28},{y+4} Z',body)
            for i in range(6):p(f'M{left+9+i*5},{y+9} L{left+24+i*5},{front+1} L{left+26+i*5},{front+1} L{left+11+i*5},{y+9} Z',edge)
            p(f'M{left+27},{front+14} H{left+42} L{left+43},{front+16} H{left+27} Z',accent)
            if detail=='radiating':
                # The eight-antenna Archer AX80 has distinctive radiating top ribs.
                for i in range(6):
                    x=left+19+i*12
                    p(f'M120,{y+12} L{x},{y-3} L{x+5},{y-3} L124,{y+13} Z','#858F97')
                    x=right-19-i*12
                    p(f'M120,{y+12} L{x},{front+1} L{x-5},{front+1} L116,{y+13} Z','#68727C')
            elif detail=='merc-shield':
                p(f'M{left+16},{y+7} L{left+43},{front+2} L120,{y+14} L{right-43},{front+2} L{right-16},{y+7} L{right-44},{front+7} H{left+44} Z',edge)
            elif detail=='merc90':
                p(f'M{left+8},{y+7} L{left+46},{y+8} L{left+71},{front+4} H{right-71} L{right-46},{y+8} L{right-8},{y+7} L{right-23},{front+4} H{left+23} Z',edge)
                p(f'M94,{y+1} L146,{y+1} L159,{front-1} H81 Z',top)
            elif detail=='tuf':
                p(f'M{left+39},{y+6} L{left+53},{front+2} H{right-53} L{right-39},{y+6} Z',edge)
                p(f'M113,{y+8} H127 L132,{y+13} L120,{y+19} L108,{y+13} Z',top)
        else:
            p(f'M{left},{y+2} Q{left},{y-5} {left+8},{y-5} H{right-8} Q{right},{y-5} {right},{y+2} L{right+5},{front+3} Q{right+6},{front+13} {right-7},{front+14} H{left+7} Q{left-6},{front+14} {left-5},{front+3} Z',edge)
            p(f'M{left},{y+3} Q{left},{y-5} {left+8},{y-5} H{right-8} Q{right},{y-5} {right},{y+3} L{right+5},{front+1} Q{right+5},{front+6} {right-5},{front+6} H{left+5} Q{left-5},{front+6} {left-5},{front+1} Z',top)
            p(f'M{left-5},{front+4} Q{left-3},{front+9} {left+5},{front+9} H{right-5} Q{right+4},{front+9} {right+5},{front+4} V{front+9} Q{right},{front+14} {right-5},{front+14} H{left+5} Q{left-5},{front+14} {left-5},{front+9} Z',body)
            if detail in ('vents','ribs','diamond','hopper','poe','flint','netis','redmi'):
                for i in range(11 if detail in ('ribs','flint') else 7):
                    x=left+16+i*(width-32)/(10 if detail in ('ribs','flint') else 6)
                    if detail=='netis':
                        for j in range(3):rect(x,y+3+j*6,10,2,edge)
                    elif detail=='redmi':
                        rect(x,y+4,3,7,edge)
                    else:
                        p(f'M{x},{y+1} L{x+4},{y+1} L{x+6},{front-8} H{x+3} Z',edge)
            if detail=='diamond':
                p(f'M120,{y+1} L142,{y+depth/2} L120,{front-1} L98,{y+depth/2} Z',body)
            for i in range(5):
                x=left+width/2-18+8*i;rect(x,front+10,3,2,accent if i<2 else top)
            if detail=='hopper':
                rect(right-20,front+10,8,2,accent)
            if detail=='poe':
                rect(right-26,front+10,12,2,accent)
            if detail=='travel':
                rect(left+12,front+10,10,3,accent)
    xml='<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="240dp" android:height="150dp" android:viewportWidth="240" android:viewportHeight="150">\n'
    for d,c in paths:xml+=f'    <path android:fillColor="{c}" android:pathData="{d}"/>\n'
    xml+='</vector>\n';(res/(name+'.xml')).write_text(xml)
# Colors and major silhouettes from OEM product pages. Decorative, not pixel exact.
W=('#DBDFE5','#F5F6F8','#A7B3C2','#497E9B')
B=('#2C323A','#4B535C','#14191F','#7CC6A8')
G=('#22272E','#3A424C','#12171D','#E3AD59')
artwork('keenetic_sprinter','flat',*W,n=4,width=128,depth=30,detail='vents')
artwork('keenetic_hopper','flat',*W,n=4,width=128,depth=31,detail='hopper')
artwork('keenetic_challenger','puck',*W,n=0)
artwork('cudy_h','flat',*W,n=4,width=164,depth=28,detail='vents')
artwork('cudy_p','flat',*W,n=4,width=164,depth=29,detail='poe')
artwork('asus_ax52','flat',*B,n=4,width=134,depth=28,detail='diamond')
artwork('asus_ax59u','tower',*B,n=0)
artwork('asus_tuf4200','angular',*G,n=4,width=152,depth=30,detail='tuf')
artwork('asus_tuf6000','angular',*G,n=6,width=168,depth=34,detail='tuf')
artwork('mercusys_80','angular',*B,n=4,width=142,depth=26,detail='merc-shield')
artwork('mercusys_90','angular',*B,n=8,width=168,depth=32,detail='merc90')
artwork('xiaomi_3000t','flat',*W,n=4,width=148,depth=30,detail='simple')
artwork('redmi_6000','flat',*B,n=4,width=166,depth=31,detail='redmi')
artwork('gl_beryl','travel','#486A83','#7194AC','#243F58','#BBD9E7',n=2,width=98,depth=40,detail='travel')
artwork('gl_flint','flat',*B,n=4,width=156,depth=35,detail='flint')
artwork('netis_nx31','flat',*B,n=4,width=150,depth=27,detail='netis')
artwork('tplink_eu','tpupright',*B,n=0)
artwork('tplink_ru','angular',*B,n=8,width=176,depth=33,detail='radiating')

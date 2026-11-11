#!/usr/bin/env python3
"""Build-time only: static instances for the native renderer; requires fonttools."""
from pathlib import Path
from fontTools.ttLib import TTFont
from fontTools import subset
from fontTools.varLib.instancer import instantiateVariableFont
root=Path(__file__).resolve().parents[1]
for label,weight,optical in [('Regular',400,17),('Medium',500,18),('Semibold',600,17)]:
    font=TTFont(root/'assets/fonts/GoogleSans-Variable.ttf')
    options=subset.Options();options.layout_features=['*'];options.name_IDs=['*'];options.name_legacy=True;options.name_languages=['*']
    sub=subset.Subsetter(options=options);sub.populate(unicodes=list(range(0x250))+list(range(0x400,0x530))+list(range(0x2000,0x2200)));sub.subset(font)
    font=instantiateVariableFont(font,{'opsz':optical,'wght':weight,'GRAD':0},inplace=True)
    values={1:'iDRUG Material Sans',2:label,4:f'iDRUG Material Sans {label}',6:f'iDRUGMaterialSans-{label}',16:'iDRUG Material Sans',17:label}
    for record in font['name'].names:
        if record.nameID in values:record.string=values[record.nameID].encode(record.getEncoding())
    font.save(root/f'assets/fonts/MaterialSans-{label}.ttf')
    print(label,weight,optical)

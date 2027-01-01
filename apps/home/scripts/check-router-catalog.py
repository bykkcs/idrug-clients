#!/usr/bin/env python3
"""Check catalog metadata/artwork without Android SDK or touching any router."""
from pathlib import Path
import re, json,subprocess,sys,xml.etree.ElementTree as ET
root=Path(__file__).resolve().parents[1]
subprocess.run([sys.executable,root/'scripts/generate-router-catalog.py','--check'],check=True)
rows=json.loads((root/'docs/firmware-lab/router-catalog.json').read_text())['profiles']
res=root/'android/app/src/main/res'
kotlin=(root/'android/app/src/main/java/pw/idrug/home/RouterPicker.kt').read_text()
ns='{http://schemas.android.com/apk/res/android}'
art={r['art'] for r in rows}
assert len(art)==19
for name in art:
 assert f'"{name}" -> R.drawable.{name}' in kotlin
 if name=='wr3000s':
  assert (res/'drawable-nodpi/wr3000s.png').read_bytes()[:8]==b'\x89PNG\r\n\x1a\n'
 else:
  doc=ET.parse(res/f'drawable/{name}.xml').getroot()
  assert doc.tag=='vector' and doc.attrib[ns+'viewportWidth']=='240' and doc.attrib[ns+'viewportHeight']=='150'
  assert len(doc)>1 and all(p.tag=='path' and p.attrib[ns+'pathData'].startswith('M') for p in doc)
print('PASS: 19 distinct art resources incl. original Cudy and 18 original vectors; all references exist')

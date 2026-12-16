"""Export the same service sets as Android's ServiceCatalog, without runtime SQLite."""
import json, sqlite3, sys
from pathlib import Path
src=Path(sys.argv[1]).resolve()
with sqlite3.connect(src.as_uri()+'?mode=ro', uri=True) as db:
    services=json.loads(db.execute("SELECT value FROM metadata WHERE key='supportedServices'").fetchone()[0])
    rows=[{} for _ in range(4)]
    for service in services:
        for t,value in db.execute('SELECT type,value FROM rules WHERE source=?',(service,)):
            if t not in range(4) or not value: continue
            v=value.strip()
            if t in (2,3): v=v.lower()
            if t==2: v=v.lstrip('.')
            if v: rows[t][v]=1
assert rows[2] or rows[3]
data=dict(zip(['ipv4Cidrs','ipv6Cidrs','domainSuffixes','domainKeywords'],map(list,rows)))
print('Service catalog:',len(services),'services,',sum(map(len,rows)),'unique rules')
Path(sys.argv[2]).write_text(json.dumps(data,separators=(',',':'),ensure_ascii=False),encoding='utf-8')

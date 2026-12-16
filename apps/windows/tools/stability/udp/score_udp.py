"""Score a local UDP lab capture. 0 passes the selected scenario, 1 regression, 2 invalid."""
import csv,json,sys
from pathlib import Path
def score(path):
 with Path(path).open(encoding='utf-8-sig',newline='') as f: rows=list(csv.DictReader(f))
 def require(ok):
  if not ok: raise ValueError('unexpected samples or phase sequence')
 require(len(rows) in (38,60,164))
 require([int(r['sample']) for r in rows]==list(range(len(rows))))
 require(all(int(a['relative_ms'])<int(b['relative_ms']) for a,b in zip(rows,rows[1:])))
 require(all(r['old'] in ('0','1') and r['loopback_control'] in ('0','1') and (r['fresh']=='-' if i<18 else r['fresh'] in ('0','1')) for i,r in enumerate(rows)))
 phases=['before']*10+['silent' if len(rows)==38 else 'down']*8
 if len(rows)==38:
  phases+=['replies_resumed']*20
 elif len(rows)==164:phases+=['restored']*136+['after_idle']*10
 else:
  require(rows[38]['phase'] in ['old_flow_renewed','core_restarted'])
  phases+=['restored']*20+[rows[38]['phase']]*22
 require(phases==[r['phase'] for r in rows])
 out={}
 for name in dict.fromkeys(phases):
  a=[r for r in rows if r['phase']==name]
  out[name]={key:[sum(r[key]=='1' for r in a),sum(r[key]!='-' for r in a)] for key in ('old','fresh','loopback_control')}
  out[name]['span_ms']=int(a[-1]['relative_ms'])-int(a[0]['relative_ms'])
 baseline=all(r['old']=='1' for r in rows[:10]) and all(r['old']=='0' for r in rows[10:18])
 control=all(r['loopback_control']=='1' for r in rows) and all(r['fresh']=='1' for r in rows[18:])
 if not baseline or not control:raise ValueError('baseline or control invalid')
 window=rows[18:(154 if len(rows)==164 else 38)]
 first=next((i for i in range(len(window)-2) if all(r['old']=='1' for r in window[i:i+3])),None)
 delay=None if first is None else int(window[first]['relative_ms'])-int(window[0]['relative_ms'])
 natural=delay is not None and delay<=5000 and all(r['old']=='1' for r in window[first:])
 if len(rows)==60: ok=all(r['old']=='1' for r in rows[38:])
 elif len(rows)==38:ok=natural and first==0
 else:ok=natural and all(r['old']=='1' for r in rows[154:])
 return dict(scenario=phases[-1],status='PASS' if ok else 'FAIL',automatic_recovery_before_intervention=natural,delay_until_first_of_three_ms=delay,phases=out)
if __name__=='__main__':
 if len(sys.argv)!=2:sys.exit('usage: score_udp.py input.csv')
 try:
  result=score(sys.argv[1])
 except (OSError,ValueError,KeyError,IndexError,csv.Error) as e:
  print(json.dumps(dict(status='INVALID',reason=type(e).__name__)));sys.exit(2)
 print(json.dumps(result,indent=2))
 sys.exit(0 if result['status']=='PASS' else 1)

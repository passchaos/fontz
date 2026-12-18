#!/usr/bin/env python3
import argparse,hashlib,json,math,re,statistics,subprocess
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('base');p.add_argument('candidate');p.add_argument('--rounds',type=int,default=7);p.add_argument('--output',required=True);p.add_argument('--target-ns',type=int,default=20000000);a=p.parse_args()
if a.rounds<3 or a.rounds%2==0:p.error('odd rounds >=3 required')
if hashlib.sha256(Path(a.base).read_bytes()).digest()==hashlib.sha256(Path(a.candidate).read_bytes()).digest():raise RuntimeError('identical executables')
samples=[];cases=[];calibration=[]
def invoke(label,case,mode,optical,iters):
 flags=['--case='+case,'--mode='+mode,'--opsz='+optical,'--iterations='+str(iters),'--warmup=1000']
 proc=subprocess.run(['/usr/bin/time','-l',getattr(a,label),*flags],capture_output=True,text=True,check=True)
 report=json.loads(proc.stdout);rss=re.search(r'(\d+)\s+maximum resident set size',proc.stderr)
 if not report['passed'] or len(report['rows'])!=1 or rss is None:raise RuntimeError('incomplete report')
 row=report['rows'][0]
 if not row['exact_identity_and_sequence_passed'] or row['checksum']!=row['expected_checksum'] or row['filter_calls_per_query']!=row['expected_filter_calls_per_query'] or row['filter_sequence_checksum']!=row['expected_filter_sequence_checksum'] or row['warm_query_scratch']['live_bytes']!=0:raise RuntimeError('identity/order/scratch contract')
 n=row['snapshot']['faces'];v=row['snapshot']['visible_faces'];reject=mode=='preferred_reject'
 expected_calls=(int(n>512) if label=='base' else 0)+int(reject and v>512)
 expected_bytes=(n*4 if label=='base' and n>512 else 0)+(v*4 if reject and v>512 else 0)
 alloc=row['warm_query_scratch']
 if alloc['alloc_calls']!=iters*expected_calls or alloc['successful_allocations']!=iters*expected_calls or alloc['allocated_bytes']!=iters*expected_bytes or alloc['freed_bytes']!=iters*expected_bytes or alloc['free_calls']!=iters*expected_calls or alloc['resize_calls'] or alloc['remap_calls']:raise RuntimeError('scratch allocation contract mismatch')
 return dict(variant=label,report=report,rss_bytes=int(rss.group(1)))
for name in ['n64','n512','n513','n4096','mixed513_385','named_ttc']:
 for mode in (['preferred_accept'] if name=='named_ttc' else ['preferred_accept','preferred_reject']):
  for optical in ['20','null']:
   pilot=invoke('candidate',name,mode,optical,10000);rate=pilot['report']['rows'][0]['ns_per_query'];iters=max(10000,min(2000000,math.ceil(a.target_ns/max(rate,1))));calibration.append(dict(case=name,mode=mode,opsz=optical,iterations=iters,pilot=pilot))
   observations=[]
   for r in range(a.rounds):
    for label in (['base','candidate'] if r%2==0 else ['candidate','base']):
     sample=invoke(label,name,mode,optical,iters);sample['round']=r;observations.append(sample);samples.append(sample)
   reports=[s['report'] for s in observations];rows=[v['rows'][0] for v in reports]
   for field in ['input_sha256','benchmark_source_sha256','fixture_source_sha256','production_matching_source_sha256','checksum']:
    if len({str(v[field]) for v in reports})!=1:raise RuntimeError('cross-binary '+field+' mismatch')
   for field in ['selected','selected_identity_checksum','filter_calls_per_query','filter_sequence_checksum','expected_checksum','corpus_sha256','corpus_bytes','corpus_files']:
    if len({json.dumps(v[field],sort_keys=True) for v in rows})!=1:raise RuntimeError('row '+field+' mismatch')
   old=[s['report']['rows'][0]['ns_per_query'] for s in observations if s['variant']=='base'];new=[s['report']['rows'][0]['ns_per_query'] for s in observations if s['variant']=='candidate'];rss={label:statistics.median(s['rss_bytes'] for s in observations if s['variant']==label) for label in ['base','candidate']}
   c=dict(case=name,mode=mode,opsz=optical,iterations=iters,base_min=min(old),base_max=max(old),base_median=statistics.median(old),candidate_min=min(new),candidate_max=max(new),candidate_median=statistics.median(new),speedup=statistics.median(old)/statistics.median(new),strict=max(new)<min(old),rss_median=rss,time_gate=statistics.median(new)<=statistics.median(old)*1.02,rss_gate=rss['candidate']<=rss['base']*1.05)
   cases.append(c);print(json.dumps(c),flush=True)
result=dict(rounds=a.rounds,scope='full retained ReadLease catalog query; unpinned M5 Pro macOS; no external-reference or UI latency claim',binaries={label:dict(path=getattr(a,label),sha256=hashlib.sha256(Path(getattr(a,label)).read_bytes()).hexdigest()) for label in ['base','candidate']},calibration=calibration,cases=cases,samples=samples,quality_passed=True,all_time_gates=all(c['time_gate'] for c in cases),all_rss_gates=all(c['rss_gate'] for c in cases))
Path(a.output).write_text(json.dumps(result,indent=2)+'\n')

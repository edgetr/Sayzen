from pathlib import Path
import sys,json,csv,math,statistics
R=Path('D:/dev/tools/speech-perf');sys.path.insert(0,str(R/'python-libs'))
import matplotlib;matplotlib.use('Agg')
import matplotlib.pyplot as plt
D=json.loads((R/'summary.json').read_text());runs={x['name']:x for x in D['runs']}
def q(a,p):a=sorted(a);return a[math.ceil(len(a)*p)-1]
fig,axes=plt.subplots(2,3,figsize=(12,6.5),layout='constrained')
for row,kind in enumerate(['cpu','gpu']):
 ref=[x for x in D['runs'] if x['name'].startswith('threads-'+kind+'-A')]
 vals=[]
 for t in [2,4,7,8]:
  group=[runs[f'threads-{kind}-B-{t}']] if t!=8 else ref
  names={x['name'] for x in group};samples=[x['text'] for x in D['dictations'] if x['run'] in names]
  chars=[]
  for x in group:chars += [float(e[2]) for e in csv.reader((R/(x['name']+'.csv')).open()) if e[0]=='char']
  cpu=sum(x['cpu']*x['seconds'] for x in group)/sum(x['seconds'] for x in group)
  vals.append((q(samples,.5),q(samples,.95),cpu,q(chars,.95)))
 x=[2,4,7,8]
 axes[row,0].plot(x,[v[0]/1000 for v in vals],'o-',label='Text p50');axes[row,0].plot(x,[v[1]/1000 for v in vals],'s-',label='Text p95');axes[row,0].set_ylabel(('CPU base' if kind=='cpu' else 'Vulkan Turbo')+'\nSeconds after key-up');axes[row,0].legend(frameon=False,fontsize=8)
 axes[row,1].bar(x,[v[2] for v in vals],width=.65,color=['#aaa','#2973a3','#aaa','#2973a3']);axes[row,1].set_ylabel('Native CPU % (100 = one core)')
 axes[row,2].plot(x,[v[3] for v in vals],'o-',color='#9a5628');axes[row,2].set_ylabel('Input p95 (ms)')
 for ax in axes[row]:ax.set_xticks(x);ax.set_xlabel('Whisper host threads');ax.grid(axis='y',alpha=.18);ax.spines[['top','right']].set_visible(False)
fig.suptitle('Silent laptop thread trials: latency against load and foreground input',fontsize=13)
fig.supxlabel('8 threads: 40 pooled A/A2 dictations; others: 10 each. Early trials; all tuning later rejected. Native PID only.',fontsize=9)
fig.savefig(R/'thread-trials.png',dpi=160);plt.close(fig)
print('Saved thread-trials.png')

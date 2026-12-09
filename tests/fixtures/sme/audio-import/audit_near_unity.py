#!/usr/bin/env python3
"""Independent direct-formula audit contributed during T010-B review.
Original source: import-independent/near_unity_audit.py. No production table.
Run with OPENBLAS_NUM_THREADS=1; Python3.12, NumPy2.3.5. CC0-1.0.
"""
import numpy as np,json
from pathlib import Path
phases=np.array([0,1/48000,.25,.5-1/48000,.5,.5+1/48000,.75,1-1/48000]);n=np.arange(-134,135);worst=(-1000,None)
for start in range(48001,50001,50):
 rates=np.arange(start,min(start+50,50001));ratio=48000/rates
 x=(n[None,None,:]-phases[None,:,None])*ratio[:,None,None]
 h=.94*np.sinc(.94*x)*(.42+.5*np.cos(np.pi*x/128)+.08*np.cos(np.pi*x/64));h[np.abs(x)>=128]=0;h/=h.sum(axis=2)[:,:,None]
 freqs=(24000/rates)[:,None]+np.linspace(0,1,65)[None,:]*(.5-24000/rates)[:,None]
 ex=np.exp(-2j*np.pi*n[None,:,None]*freqs[:,None,:])
 response=np.einsum('rpn,rnf->rpf',h,ex,optimize=True);db=20*np.log10(np.maximum(np.abs(response),1e-300));j=np.unravel_index(np.argmax(db),db.shape);value=float(db[j])
 if value>worst[0]:worst=(value,dict(rate=int(rates[j[0]]),phase=float(phases[j[1]]),frequency_hz=float(freqs[j[0],j[2]]*rates[j[0]])))
 assert value<=-80,(value,j)
result=dict(rates=2000,phases=8,stop_frequencies=65,worst_db=worst[0],location=worst[1],method='independent direct sinc/Blackman formula, complete integer rates 48001..50000 Hz')
print(json.dumps(result,indent=2));Path(__file__).with_name('near-unity-oracle.json').write_text(json.dumps(result,indent=2)+'\n')

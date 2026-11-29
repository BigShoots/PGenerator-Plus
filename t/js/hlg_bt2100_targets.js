// HLG greyscale targets follow the ITU-R BT.2100 reference display model:
// inverse OETF to scene light, OOTF with gamma 1.2 + 0.42*log10(Lw/1000),
// black lift beta = sqrt(3*(Lb/Lw)^(1/gamma)) on the signal.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const source=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-app.js'),'utf8');
const names=['hlgOotf','hlgOetf','hlgInverseOetf','hlgBlackLift','hlgEotf','hlgInverseEotfSignal','hlgSignalToDisplayLinear'];
const context={};
vm.createContext(context);
for(const name of names){
 const code=source.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(code) vm.runInContext(code,context);
}
for(const name of ['hlgOotf','hlgOetf','hlgEotf','hlgInverseEotfSignal']) assert.equal(typeof context[name],'function',name+' found');
const close=(actual,expected,tol,label)=>assert.ok(Math.abs(actual-expected)<=tol,`${label}: ${actual} != ${expected}`);

// Independent reference implementation of BT.2100 HLG.
const a=0.17883277,b=0.28466892,c=0.55991073;
const invOetf=v=>v<=0.5?v*v/3:(Math.exp((v-c)/a)+b)/12;
const gammaFor=lw=>1.2+0.42*Math.log10(lw/1000);
const refEotf=(v,lb,lw)=>{const g=gammaFor(lw),beta=Math.sqrt(3*Math.pow(lb/lw,1/g));return lw*Math.pow(invOetf((1-beta)*v+beta),g);};

// System gamma across the BT.2100 range, not a flat 1.2 below 1000 cd/m2.
close(context.hlgOotf(1000),1.2,1e-12,'gamma at 1000');
close(context.hlgOotf(400),gammaFor(400),1e-12,'gamma at 400');
close(context.hlgOotf(600),gammaFor(600),1e-12,'gamma at 600');
close(context.hlgOotf(2000),gammaFor(2000),1e-12,'gamma at 2000');

// Headline values: 50% at 1000 cd/m2 is ~50.7 nits, 75% is ~203 (HDR reference white).
close(context.hlgEotf(0.5,0,1000),50.66,0.05,'50% at 1000');
close(context.hlgEotf(0.75,0,1000),203.0,0.5,'75% at 1000');
close(context.hlgEotf(1,0,1000),1000,1e-3,'100% at 1000');
close(context.hlgEotf(0,0,1000),0,1e-12,'0% at 1000 with no black');

// Black lift: signal 0 lands on Lb, and the whole curve matches the reference.
for(const [lb,lw] of [[0,1000],[0.05,1000],[0.1,600],[0.005,1500],[0.2,400]]){
 close(context.hlgEotf(0,lb,lw),lb,1e-9,`black at Lb=${lb} Lw=${lw}`);
 for(const v of [0.05,0.1,0.25,0.5,0.6,0.75,0.9,1]){
  close(context.hlgEotf(v,lb,lw),refEotf(v,lb,lw),1e-9*lw,`eotf(${v}) Lb=${lb} Lw=${lw}`);
  close(context.hlgInverseEotfSignal(refEotf(v,lb,lw),lb,lw),v,1e-6,`inverse(${v}) Lb=${lb} Lw=${lw}`);
 }
}
close(context.hlgSignalToDisplayLinear(0.5,0,1000),refEotf(0.5,0,1000)/1000,1e-12,'relative display linear');
console.log('PASS HLG BT.2100: system gamma, 50%/75% anchors, black lift, inverse');

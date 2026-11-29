// SDR measured gamma uses the same signal basis as the target line (the code
// that was sent), and per-point gamma treats every ire as a percentage.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const dir=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(dir,'webui-app.js'),'utf8');
const grab=(name,required=true)=>{
 const code=app.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(required) assert.ok(code,name+' found');
 return code||'';
};
let mode='sdr',custom=false;
const context={
 meterReadings:[],
 meterActiveCalibrationTargetContext:null,
 meterChartSignalMode:()=>mode,meterActiveChartSignalMode:()=>mode,
 meterChartIsHdr:()=>mode!=='sdr',meterChartIsDv:()=>mode==='dv',meterChartIsPq:()=>mode==='hdr10'||mode==='dv',meterChartIsHlg:()=>mode==='hlg',
 meterGreyAllowsHeadroomTargets:()=>false,
 meterGreyscaleCustomTargetActive:()=>custom,
 meterGreyStimulusFraction:ire=>ire/100,
 // 8-bit Limited decode.
 meterGreySignalFractionFromCode:code=>(Number(code)-16)/219,
 meterReadingLuminanceNits:r=>r.luminance,
};
vm.createContext(context);
for(const name of ['meterReadingIsGreyscale','meterReadingAnalysisIre','meterReadingGammaAnalysisIre','meterGreyTargetSignal',
 'meterGammaSignalFraction','effectiveGamma','effectiveGammaTopSlope','meterGreyscaleGammaValue'])
 vm.runInContext(grab(name),context);
for(const name of ['meterGammaHasHeadroomAnchor','meterGammaRunHasLgCodeScale','meterPrintedGammaIre']) vm.runInContext(grab(name,false),context);
const close=(a,b,tol,label)=>assert.ok(a!=null&&Math.abs(a-b)<=tol,`${label}: ${a} != ${b}`);

// A display exactly on a 2.2 target, 8-bit Limited: the code sent at 50% is
// 126 (50.228%), at 60% 147 (59.817%).
for(const [ire,code] of [[50,126],[60,147],[10,38],[90,213]]){
 const signal=(code-16)/219;
 const rd={ire,r:code,g:code,b:code,luminance:100*Math.pow(signal,2.2)};
 close(context.meterGreyscaleGammaValue(rd,100,0),2.2,1e-9,`on-target ${ire}% reads 2.2`);
 if(context.meterPrintedGammaIre) close(context.meterPrintedGammaIre(rd,ire),signal*100,1e-9,`printed gamma basis ${ire}%`);
}
// Stamped readings and custom greyscale stay on their stamp / slot.
close(context.meterReadingGammaAnalysisIre({ire:50,analysis_ire:50,r:126,g:126,b:126}),50,0,'analysis_ire stamp kept');
custom=true;
close(context.meterReadingGammaAnalysisIre({ire:50,r:126,g:126,b:126}),50,0,'custom greyscale keeps the slot');
custom=false;
// A code on another scale (10-bit code read as 8-bit) is far from the slot: keep the slot.
close(context.meterReadingGammaAnalysisIre({ire:50,r:502,g:502,b:502}),50,0,'off-scale code keeps the slot');

// Percent at or below 1 is a percent, not a fraction.
close(context.meterGammaSignalFraction(1),0.01,1e-12,'1% is 0.01');
close(context.meterGammaSignalFraction(0.913),0.00913,1e-12,'0.913% is 0.00913');
close(context.effectiveGamma(100*Math.pow(0.01,2.2),100,1),2.2,1e-9,'1% step has a gamma');
close(context.effectiveGamma(100*Math.pow(0.00913,2.4),100,0.913),2.4,1e-9,'0.913% step gamma');
close(context.effectiveGammaTopSlope(100,100,100,100*Math.pow(0.01,2.2),1),2.2,1e-9,'top slope with a 1% previous step');
console.log('PASS SDR measured gamma follows the sent signal; percents below 1');

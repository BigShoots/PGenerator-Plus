// HCFR-style SDR saturation sweeps send gamma-2.22 codes regardless of the
// selected Target Gamma. Their targets must be what the selected curve makes
// of those codes (per channel), not the constant Y of the 2.22 authoring.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const dir=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(dir,'webui-app.js'),'utf8');
const colourMath=fs.readFileSync(path.join(dir,'webui-colour-math.js'),'utf8');
const grab=(name,required=true)=>{
 const code=app.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(required) assert.ok(code,name+' found');
 return code||'';
};

const RGB_TO_XYZ=[[0.4124564,0.3575761,0.1804375],[0.2126729,0.7151522,0.0721750],[0.0193339,0.1191920,0.9503041]];
const XYZ_TO_RGB=[[3.2404542,-1.5371385,-0.4985314],[-0.9692660,1.8760108,0.0415560],[0.0556434,-0.2040259,1.0572252]];
const gamut={rgbToXyz:RGB_TO_XYZ,xyzToRgb:XYZ_TO_RGB};
const wp={x:0.3127,y:0.3290,X:0.3127/0.3290,Y:1,Z:(1-0.3127-0.3290)/0.3290};
let gammaSel='2.4',black=0;
const context={
 meterActiveSeriesType:'saturations',
 meterActiveCalibrationTargetContext:null,
 meterReadings:[],
 meterChartIsHdr:()=>false,meterChartIsDv:()=>false,meterChartIsPq:()=>false,meterChartIsHlg:()=>false,
 meterDvMapModeValue:()=>'2',
 meterGreyAllowsHeadroomTargets:()=>false,meterGreyscaleCustomTargetActive:()=>false,
 meterGreyChartUsesPqTarget:()=>false,
 meterGreyChartTargetGammaSelection:()=>gammaSel,
 meterBlackReadingY:()=>black,
 meterSaturationSolveGamut:()=>gamut,meterAnalysisGamut:()=>gamut,
 meterTargetWhitePoint:()=>wp,
 meterGreyscaleChartWhiteReference:()=>({luminance:100}),
 meterReadingLuminanceNits:r=>r?r.luminance:null,
 meterGreyTargetPeak:v=>v,meterColorReferenceNits:()=>100,meterColorSeriesReferenceNits:()=>100,
 meterCanonicalSeriesStep:()=>null,
 meterReadingIsSdr26LegalPeak:()=>false,
 meterColorSeriesNeutralUsesGreyscaleAnalysis:r=>r.r===r.g&&r.g===r.b,
 meterColorTargetCodeRange:()=>({min:16,span:219}),
 meterReadingAnalysisIre:r=>r.ire,
};
vm.createContext(context);
vm.runInContext(colourMath,context);
for(const name of ['xyzToLinRgb','linRgbToXyz','meterHcfrQuantizedSignal','meterGreyTargetSignal','meterGreyTargetLuminance',
 'meterTargetXYZForReading','meterNeutralColorGreyscaleReading','meterGreyChartTargetXYZForReading'])
 vm.runInContext(grab(name),context);
for(const name of ['meterHcfrSdrTargetSignals','meterHcfrSdrTargetXYZ']) vm.runInContext(grab(name,false),context);
// meterGreyChartTargetXYZForReading's normal path needs more collaborators;
// the HCFR case returns before reaching them.
Object.assign(context,{meterGreyscaleTargetSlotIre:()=>null,meterDvAbsoluteReadingTargetY:()=>null,
 meterGreyscaleTargetYFromYn:(yn,peak)=>yn*peak,meterGreyTargetLuminance:context.meterGreyTargetLuminance});

const close=(a,b,tol,label)=>assert.ok(Math.abs(a-b)<=tol,`${label}: ${a} != ${b}`);
const mul=(M,v)=>M.map(r=>r[0]*v[0]+r[1]*v[1]+r[2]*v[2]);
const bt1886=(v,lw,lb)=>{const g=2.4,d=Math.pow(lw,1/g)-Math.pow(lb,1/g);return Math.pow(d,g)*Math.pow(Math.max(0,v+Math.pow(lb,1/g)/d),g);};

// Authoring as HCFR does it: point on the saturation line, constant Y of the
// colour's primary, codes at gamma 2.22 on the 219-step lattice.
function authored(colour,sat){
 const ep={Red:[0.64,0.33],Green:[0.30,0.60],Blue:[0.15,0.06]}[colour];
 const K={Red:0.2126729,Green:0.7151522,Blue:0.0721750}[colour];
 const x=wp.x+sat*(ep[0]-wp.x),y=wp.y+sat*(ep[1]-wp.y);
 return {name:`${colour} ${sat*100}%`,series_color:colour,sat_pct:sat*100,ire:sat*100,series_mode:'hcfr-constant-luminance',
  target_x:x,target_y:y,target_Yn:K};
}
function expected(step,curve){
 const {target_x:x,target_y:y,target_Yn:Yn}=step;
 const lin=mul(XYZ_TO_RGB,[x/y*Yn,Yn,(1-x-y)/y*Yn]);
 const sig=lin.map(v=>Math.round(Math.pow(Math.max(0,Math.min(1,v)),1/2.22)*219)/219);
 const light=sig.map(curve);
 const xyz=mul(RGB_TO_XYZ,light);
 return {X:xyz[0],Y:xyz[1],Z:xyz[2]};
}
function check(step,curve,label){
 const got=context.meterTargetXYZForReading(step);
 const want=expected(step,curve);
 for(const k of ['X','Y','Z']) close(got[k],want[k],1e-9,`${label} ${k}`);
 return got;
}

// Gamma 2.4: Red 50% must be darker than the constant-Y 2.22 authoring.
gammaSel='2.4';black=0;
const red50=authored('Red',0.5);
const g24=check(red50,s=>Math.pow(s,2.4)*100,'Red 50% gamma 2.4');
assert.ok(g24.Y<red50.target_Yn*100-0.5,`gamma 2.4 Red 50% Y ${g24.Y} is below the 2.22 constant ${red50.target_Yn*100}`);
check(authored('Blue',0.25),s=>Math.pow(s,2.4)*100,'Blue 25% gamma 2.4');
// A 100% primary stays on its corner and keeps K*white under a power curve.
const red100=check(authored('Red',1),s=>Math.pow(s,2.4)*100,'Red 100% gamma 2.4');
close(red100.Y,21.26729,1e-6,'Red 100% Y');

// BT.1886 with a measured black: black lifts each channel.
gammaSel='bt1886';black=0.05;
check(red50,s=>bt1886(s,100,0.05),'Red 50% BT.1886');
check(authored('Green',0.75),s=>bt1886(s,100,0.05),'Green 75% BT.1886');

// Power curves ignore the black floor per channel (no hard clip at Lb).
gammaSel='2.2';black=0.05;
check(authored('Red',1),s=>Math.pow(s,2.2)*100,'Red 100% gamma 2.2 with black');

// The neutral 0% step follows the same rule through the greyscale route.
gammaSel='2.4';black=0;
const red0=Object.assign(authored('Red',0),{r:120,g:120,b:120});
const clone=context.meterNeutralColorGreyscaleReading(red0);
assert.ok(clone._hcfr_sdr_target,'neutral carries the HCFR target');
const want0=expected(red0,s=>Math.pow(s,2.4)*100);
close(context.meterGreyChartTargetXYZForReading(clone).Y,want0.Y,1e-9,'Red 0% neutral Y');

// Other series keep their stamped targets.
context.meterActiveSeriesType='colors';
assert.equal(context.meterHcfrSdrTargetSignals(red50),null,'not applied outside saturation sweeps');
context.meterActiveSeriesType='saturations';
assert.equal(context.meterHcfrSdrTargetSignals({...red50,series_mode:''}),null,'not applied to non-HCFR sweeps');
context.meterChartIsHdr=()=>true;
assert.equal(context.meterHcfrSdrTargetSignals(red50),null,'not applied in HDR');
console.log('PASS HCFR SDR saturation targets follow the selected curve');

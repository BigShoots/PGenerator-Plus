// HLG colour patches follow the ITU-R BT.2100 reference display: the OOTF is
// applied on the scene luminance of the whole R'G'B' triplet (BT.2020
// container), Fd = Lw * Ys^(gamma-1) * Es, not on each channel alone.
// Covers the triplet EOTF and its inverse, the code-triplet decoders (patch
// preview, colour targets, live measured codes), client step retargeting and
// the HLG authoring level round trip.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const root=path.join(__dirname,'../../usr/share/PGenerator');
const source=fs.readFileSync(path.join(root,'webui-app.js'),'utf8');
const close=(actual,expected,tol,label)=>assert.ok(Math.abs(actual-expected)<=tol,`${label}: ${actual} != ${expected}`);

// --- Independent BT.2100 HLG reference -------------------------------------
const A=0.17883277,B=0.28466892,C=0.55991073;
const invOetf=v=>v<=0.5?v*v/3:(Math.exp((v-C)/A)+B)/12;
const gammaFor=lw=>1.2+0.42*Math.log10(lw/1000);
const refRgbEotf=(rgb,lb,lw)=>{
 const g=gammaFor(lw),beta=Math.sqrt(3*Math.pow(lb/lw,1/g));
 const e=rgb.map(v=>invOetf(Math.max(0,(1-beta)*v+beta)));
 const ys=0.2627*e[0]+0.6780*e[1]+0.0593*e[2];
 return e.map(v=>lw*Math.pow(ys,g-1)*v);
};

// BT.2020 matrices from the primaries and D65, independent of the page.
const mat3inv=m=>{
 const [a,b,c]=m[0],[d,e,f]=m[1],[g,h,i]=m[2];
 const det=a*(e*i-f*h)-b*(d*i-f*g)+c*(d*h-e*g);
 return [[(e*i-f*h)/det,(c*h-b*i)/det,(b*f-c*e)/det],
         [(f*g-d*i)/det,(a*i-c*g)/det,(c*d-a*f)/det],
         [(d*h-e*g)/det,(b*g-a*h)/det,(a*e-b*d)/det]];
};
const xyz=(x,y)=>[x/y,1,(1-x-y)/y];
const rgbToXyzFor=(prim,white)=>{
 const P=[0,1,2].map(r=>prim.map(p=>xyz(p[0],p[1])[r]));
 const W=xyz(white[0],white[1]);
 const Pi=mat3inv(P);
 const S=Pi.map(row=>row[0]*W[0]+row[1]*W[1]+row[2]*W[2]);
 return P.map(row=>row.map((v,j)=>v*S[j]));
};
const BT2020=rgbToXyzFor([[0.708,0.292],[0.170,0.797],[0.131,0.046]],[0.3127,0.3290]);
const BT709=rgbToXyzFor([[0.64,0.33],[0.30,0.60],[0.15,0.06]],[0.3127,0.3290]);
const GAMUT_PRESETS={
 bt2020:{rgbToXyz:BT2020,xyzToRgb:mat3inv(BT2020)},
 bt709:{rgbToXyz:BT709,xyzToRgb:mat3inv(BT709)}
};
close(BT2020[1][0],0.2627,5e-4,'BT.2020 Y row R');
close(BT2020[1][1],0.6780,5e-4,'BT.2020 Y row G');

// --- Page functions under test ---------------------------------------------
const names=['hlgOotf','hlgOetf','hlgInverseOetf','hlgBlackLift','hlgEotf','hlgInverseEotfSignal',
 'hlgSignalToDisplayLinear','hlgRgbEotf','hlgRgbInverseEotfSignal',
 'meterDecodeSignalChannel','meterDecodeSignalRgb','meterDecodeSignalGamut',
 'meterTargetLinearToSignal','meterTargetSignalToLinear','meterDecodeColorTargetChannel',
 'meterHlgCodeTargetXYZ','meterApplyHlgCodeTargets','targetColorXYZAbs','targetChromaticityXY',
 'meterLiveXyzRgbCodes','meterGamutStimulusLinearLevel','meterSaturationStimulusLinearLevel',
 'meterGamutStimulusEncodeLevel','meterSaturationStimulusEncodeLevel','meterEncodeSaturationLinear',
 'xyzToLinRgb','linRgbToXyz'];
const state={mode:'hlg',peak:1000,minY:0,ref:1000,level:75};
const context={
 GAMUT_PRESETS,Math,Number,Array,Object,
 document:{getElementById:()=>null},
 meterChartIsHlg:()=>state.mode==='hlg',
 meterChartIsPq:()=>state.mode==='hdr10',
 meterChartIsDv:()=>false,
 meterChartIsHdr:()=>state.mode!=='sdr',
 meterDvMapModeValue:()=>'2',
 meterDvUsesPqTargetCurve:()=>false,
 meterChartHdrPeak:()=>state.peak,
 meterChartMasterMin:()=>state.minY,
 meterColorSeriesReferenceNits:()=>state.ref,
 meterSignalFractionFromCode:code=>Math.max(0,Math.min(1,(code-64)/876)),
 meterColorTargetCodeRange:()=>({min:64,span:876}),
 meterChromaPatchRangeMin:()=>64,
 meterChromaPatchRangeSpan:()=>876,
 meterLiveDisplayCodeRange:()=>({min:64,span:876}),
 meterAnalysisGamut:()=>GAMUT_PRESETS.bt2020,
 meterStimulusSolveGamut:()=>GAMUT_PRESETS.bt2020,
 meterColorLevelPercent:()=>state.level,
 meterActualSignalPercent:v=>v,
 meterGreyTargetGammaSelection:()=>'bt1886',
 meterChartBlackLevel:()=>0,
 meterBt1886BlackAwareMetricsActive:()=>false,
 meterTargetWhitePoint:()=>({x:0.3127,y:0.329}),
 meterHdrColorTargetPeak:()=>state.peak,
 meterReadings:[]
};
vm.createContext(context);
for(const name of names){
 const code=source.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 assert.ok(code,name+' found in webui-app.js');
 vm.runInContext(code,context);
}
const codeFor=s=>64+s*876;
const sig=c=>(c-64)/876;

// 1. Neutral triplets stay exactly on the greyscale curve.
for(const [lb,lw] of [[0,1000],[0.05,1000],[0.1,600],[0.005,1500]]){
 for(const v of [0.1,0.38,0.5,0.75,1]){
  const out=context.hlgRgbEotf([v,v,v],lb,lw);
  for(const ch of out) close(ch,context.hlgEotf(v,lb,lw),1e-9*lw,`neutral ${v} Lb=${lb} Lw=${lw}`);
 }
}

// 2. Coloured triplets: one OOTF gain from the triplet's scene luminance.
for(const [lb,lw] of [[0,1000],[0.05,1000],[0.1,600],[0.2,400],[0.005,2000]]){
 for(const rgb of [[1,0,0],[0,1,0],[0,0,1],[0.75,0.2,0.1],[0.3,0.6,0.9],[0.9,0.9,0.1]]){
  const want=refRgbEotf(rgb,lb,lw),got=context.hlgRgbEotf(rgb,lb,lw);
  for(let i=0;i<3;i++) close(got[i],want[i],1e-9*lw,`rgb ${rgb} ch${i} Lb=${lb} Lw=${lw}`);
  // ...and its inverse returns the signal.
  const back=context.hlgRgbInverseEotfSignal(want,lb,lw);
  for(let i=0;i<3;i++) close(back[i],rgb[i],1e-6,`inverse rgb ${rgb} ch${i} Lb=${lb} Lw=${lw}`);
 }
}
// Headline: full red at 1000 cd/m2 displays Y = 1000*0.2627^1.2 ~ 201 cd/m2,
// not the 262.7 a per-channel curve gives (R = 1000, G = B = 0).
const red=context.hlgRgbEotf([1,0,0],0,1000);
close(0.2627*red[0],1000*Math.pow(0.2627,1.2),1e-4,'red luminance');
close(red[0],1000*Math.pow(0.2627,0.2),1e-4,'red channel');

// 3. Patch preview decode (meterDecodeSignalChannel's caller) uses the triplet.
{
 const rgb=[0.8,0.3,0.15].map(codeFor);
 const got=context.meterDecodeSignalRgb(...rgb);
 const want=refRgbEotf([0.8,0.3,0.15],0,1000).map(v=>v/1000);
 for(let i=0;i<3;i++) close(got[i],want[i],1e-9,`preview decode ch${i}`);
 assert.equal(context.meterDecodeSignalGamut(),GAMUT_PRESETS.bt2020,'HLG preview decodes in BT.2020');
 const n=context.meterDecodeSignalRgb(codeFor(0.5),codeFor(0.5),codeFor(0.5));
 close(n[0],context.meterDecodeSignalChannel(codeFor(0.5)),1e-12,'neutral preview unchanged');
}

// 4. Colour targets for code triplets (targetColorXYZAbs / targetChromaticityXY).
for(const [lb,ref] of [[0,1000],[0.05,800]]){
 state.minY=lb; state.ref=ref;
 const s=[0.75,0.25,0.1];
 const t=context.targetColorXYZAbs(...s.map(codeFor));
 const d=refRgbEotf(s,lb,1000).map(v=>v*ref/1000);
 const Y=BT2020[1][0]*d[0]+BT2020[1][1]*d[1]+BT2020[1][2]*d[2];
 close(t.Y,Y,1e-6*ref,`colour target Y Lb=${lb} ref=${ref}`);
 const xy=context.targetChromaticityXY(...s.map(codeFor));
 const X=BT2020[0][0]*d[0]+BT2020[0][1]*d[1]+BT2020[0][2]*d[2];
 const Z=BT2020[2][0]*d[0]+BT2020[2][1]*d[1]+BT2020[2][2]*d[2];
 close(xy.x,X/(X+Y+Z),1e-9,'colour target x');
 close(xy.y,Y/(X+Y+Z),1e-9,'colour target y');
 // A neutral triplet gives the same Y the per-channel greyscale decode does.
 const g=context.targetColorXYZAbs(codeFor(0.6),codeFor(0.6),codeFor(0.6));
 close(g.Y,context.meterDecodeColorTargetChannel(codeFor(0.6)),1e-6*ref,'neutral colour target');
}
state.minY=0; state.ref=1000;

// 5. Live measured codes invert the display of the codes in BT.2020.
for(const lb of [0,0.05]){
 state.minY=lb;
 for(const s of [[0.75,0.25,0.1],[0.2,0.7,0.4],[0.5,0.5,0.5],[1,0,0]]){
  const codes=s.map(v=>Math.round(codeFor(v)));
  const d=refRgbEotf(codes.map(sig),lb,1000);
  const m=[0,1,2].map(r=>BT2020[r][0]*d[0]+BT2020[r][1]*d[1]+BT2020[r][2]*d[2]);
  const live=context.meterLiveXyzRgbCodes({X:m[0],Y:m[1],Z:m[2]},null);
  assert.deepEqual(Array.from(live),codes,`live codes for ${s} Lb=${lb}`);
 }
}
state.minY=0;

// 6. Client-built HLG steps take their targets from the codes.
{
 const steps=[
  {name:'Red 75%',r:Math.round(codeFor(0.75)),g:64,b:64,target_x:0.708,target_y:0.292,target_Yn:0.5},
  {name:'Gray 50',r:Math.round(codeFor(0.6)),g:Math.round(codeFor(0.6)),b:Math.round(codeFor(0.6)),target_x:0.3127,target_y:0.329,target_Yn:0.198},
  {name:'Custom',r:900,g:100,b:100,target_x:0.6,target_y:0.3,target_Yn:0.2,custom_target_nits:150}
 ];
 const out=context.meterApplyHlgCodeTargets(steps);
 const dr=refRgbEotf([sig(steps[0].r),0,0],0,1000).map(v=>v/1000);
 close(out[0].target_Yn,BT2020[1][0]*dr[0],1e-9,'red step target_Yn');
 close(out[0].target_x,0.708,1e-3,'red step keeps the BT.2020 red chromaticity');
 const gs=sig(steps[1].r);
 close(out[1].target_Yn,context.hlgEotf(gs,0,1000)/1000,1e-9,'grey step target_Yn on the greyscale curve');
 assert.equal(out[1].target_x,0.3127,'grey step keeps target white x');
 assert.equal(out[2],steps[2],'operator-entered target untouched');
 state.mode='sdr';
 assert.equal(context.meterApplyHlgCodeTargets(steps),steps,'SDR steps untouched');
 state.mode='hlg';
}

// 7. Authoring level round trip: a 75% colour level sends 75% codes (the HLG
//    encoder is the OETF, so the level must be decoded with its inverse).
for(const level of [50,75,100]){
 state.level=level;
 const want=Math.round(64+level/100*876);
 assert.equal(context.meterEncodeSaturationLinear(context.meterGamutStimulusEncodeLevel(),'Red'),want,`gamut level ${level}%`);
 assert.equal(context.meterEncodeSaturationLinear(context.meterSaturationStimulusEncodeLevel('Red'),'Red'),want,`saturation level ${level}%`);
 // Targets keep the display level (EOTF).
 close(context.meterGamutStimulusLinearLevel(),context.hlgEotf(level/100,0,1000)/1000,1e-6,`display level ${level}%`);
}
state.level=75;

console.log('PASS HLG BT.2100 colour: triplet OOTF, inverse, preview, targets, live codes, steps, level');

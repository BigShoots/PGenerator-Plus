// BT.1886 with a measured black lifts a chromatic patch per channel (ITU-R
// BT.1886 Annex 1), not like a grey of the same luminance.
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
const inv3=m=>{
 const [a,b,c]=m[0],[d,e,f]=m[1],[g,h,i]=m[2];
 const A=e*i-f*h,B=-(d*i-f*g),C=d*h-e*g,det=a*A+b*B+c*C;
 return [[A/det,-(b*i-c*h)/det,(b*f-c*e)/det],[B/det,(a*i-c*g)/det,-(a*f-c*d)/det],[C/det,-(a*h-b*g)/det,(a*e-b*d)/det]];
};
// Exact inverse, so a primary's dark channels come back as 0 and not as
// rounding residue (which the steep BT.1886 toe would amplify).
const XYZ_TO_RGB=inv3(RGB_TO_XYZ);
const gamut={rgbToXyz:RGB_TO_XYZ,xyzToRgb:XYZ_TO_RGB};
// The white the matrices map R=G=B=1 to, so the white axis is exact.
const W=RGB_TO_XYZ.map(r=>r[0]+r[1]+r[2]);
const wp={x:W[0]/(W[0]+W[1]+W[2]),y:W[1]/(W[0]+W[1]+W[2]),X:W[0]/W[1],Y:1,Z:W[2]/W[1]};
let gammaSel='bt1886',black=0.05,hdr=false;
const context={
 meterActiveSeriesType:'saturations',
 meterActiveCalibrationTargetContext:null,
 meterReadings:[],
 meterChartIsHdr:()=>hdr,meterChartIsDv:()=>false,meterChartIsPq:()=>false,meterChartIsHlg:()=>false,
 meterGreyChartTargetGammaSelection:()=>gammaSel,
 meterBlackReadingY:()=>black,
 meterAnalysisGamut:()=>gamut,meterTargetWhitePoint:()=>wp,
 meterColorSeriesReferenceNits:()=>100,meterColorReferenceNits:()=>100,
 meterWrgbChromaticReferenceNits:()=>0,
 meterActiveChartSignalMode:()=>hdr?'hdr10':'sdr',
 meterCanonicalSeriesStep:()=>null,
 meterReadingIsSdr26LegalPeak:()=>false,
 meterColorSeriesNeutralUsesGreyscaleAnalysis:()=>false,
 meterReadingIsGreyscale:()=>false,
 meterHcfrSdrTargetSignals:()=>null,
};
vm.createContext(context);
vm.runInContext(colourMath,context);
for(const name of ['xyzToLinRgb','linRgbToXyz','meterGreyscaleTargetYFromYn','meterTargetXYZForReading'])
 vm.runInContext(grab(name),context);
vm.runInContext(grab('meterBt1886ChromaticLiftXYZ',false),context);

const close=(a,b,tol,label)=>assert.ok(Math.abs(a-b)<=tol,`${label}: ${a} != ${b}`);
const bt1886=(v,lw,lb)=>{const g=2.4,d=Math.pow(lw,1/g)-Math.pow(lb,1/g);return Math.pow(d,g)*Math.pow(Math.max(0,v+Math.pow(lb,1/g)/d),g);};
const xyOf=rgb=>{const v=RGB_TO_XYZ.map(r=>r[0]*rgb[0]+r[1]*rgb[1]+r[2]*rgb[2]);const s=v[0]+v[1]+v[2];return {x:v[0]/s,y:v[1]/s,Y:v[1]};};
const reading=(name,rgb)=>{const c=xyOf(rgb);return {name,target_x:c.x,target_y:c.y,target_Yn:c.Y};};
// Per-channel BT.1886 of a linear (power 2.4) RGB stimulus, as Y in cd/m2.
const perChannelY=rgb=>rgb.reduce((sum,lin,i)=>sum+RGB_TO_XYZ[1][i]*bt1886(Math.pow(lin,1/2.4),100,black),0);

// Blue 100% of a half-level sweep, white 100, black 0.05.
const blue=reading('Blue 100%',[0,0,0.5]);
const t=context.meterTargetXYZForReading(blue);
close(t.Y,perChannelY([0,0,0.5]),1e-6,'Blue 100% Y is per-channel BT.1886');
assert.ok(t.Y<4.0,`Blue 100% target ${t.Y} is not lifted like a grey (old: ~4.8)`);
close(t.Y,3.8,0.05,'Blue 100% ~3.8 cd/m2');
// Red 75% mix: X and Z follow the per-channel model too.
const mix=[0.5,0.1,0.05];
const m=context.meterTargetXYZForReading(reading('Red 75%',mix));
const light=mix.map(lin=>bt1886(Math.pow(lin,1/2.4),100,black));
const want=RGB_TO_XYZ.map(r=>r[0]*light[0]+r[1]*light[1]+r[2]*light[2]);
close(m.X,want[0],1e-6,'mix X');close(m.Y,want[1],1e-6,'mix Y');close(m.Z,want[2],1e-6,'mix Z');
// A patch on the white axis lifts exactly like the greyscale.
const grey=context.meterTargetXYZForReading(reading('Grey',[0.3,0.3,0.3]));
close(grey.Y,bt1886(Math.pow(0.3,1/2.4),100,black),1e-4,'white-axis patch matches greyscale BT.1886');

// Continuous at black 0, and untouched outside SDR BT.1886.
black=0;
close(context.meterTargetXYZForReading(blue).Y,blue.target_Yn*100,1e-6,'black 0: authored Y');
black=0.05;gammaSel='2.4';
close(context.meterTargetXYZForReading(blue).Y,Math.max(blue.target_Yn*100,0.05),1e-6,'power 2.4 unchanged');
gammaSel='bt1886';hdr=true;
assert.equal(context.meterBt1886ChromaticLiftXYZ(blue.target_x,blue.target_y,blue.target_Yn,100,0.05),null,'no lift in HDR');
console.log('PASS BT.1886 chromatic targets lift per channel');

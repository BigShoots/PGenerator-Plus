// A saturation sweep's "<Colour> 0%" steps are neutral greys whose ire field
// holds the saturation; they must never be taken as the measured black.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const dir=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(dir,'webui-app.js'),'utf8');
const ws=fs.readFileSync(path.join(dir,'webui-workspace.js'),'utf8');
const grab=(src,name,required=true)=>{
 const code=src.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(required) assert.ok(code,name+' found');
 return code||'';
};
const context={
 meterColorTargetCodeRange:()=>({min:16,span:219}),
 meterTargetBlackLevel:()=>({useMeasured:true,value:null}),
 meterNormalizeOledBlackReading:r=>r,
 meterDisplayIsOled:()=>false,
 meterChartIsHdr:()=>false,
 meterReadingHasLuminance:r=>r&&(r.luminance!=null||r.Y!=null),
 meterSeriesBaselineBlack:null,
 meterReadings:[],
};
vm.createContext(context);
for(const name of ['meterParseSaturationReading','meterReadingIsGreyscale','meterChartBlackLevel','meterReadingIsBlackStep'])
 vm.runInContext(grab(app,name),context);
for(const name of ['meterReadingIsSaturationStep','meterRestoredBlackBaseline'])
 vm.runInContext(grab(app,name,false),context);
for(const name of ['meterHasSavedMeasuredBlack','meterSavedMeasuredBlackReading'])
 vm.runInContext(grab(ws,name),context);
// Stub out the helper if the source predates it so the behavioural checks
// below fail on the black value rather than on a ReferenceError.
if(typeof context.meterReadingIsSaturationStep!=='function') context.meterReadingIsSaturationStep=()=>false;

// HCFR Red 0%: neutral mid grey (code 126 Limited), ire 0 by saturation.
const red0={name:'Red 0%',series_color:'Red',sat_pct:0,ire:0,r:126,g:126,b:126,luminance:21.4};
const realBlack={name:'0%',ire:0,r:16,g:16,b:16,luminance:0.05};
const custom0={name:'Blue 0%',ire:0,r:16,g:16,b:16,luminance:0.04};

assert.equal(context.meterReadingIsBlackStep(red0),false,'Red 0% is not a black step');
assert.equal(context.meterReadingIsBlackStep(realBlack),true,'a real 0% is a black step');
assert.equal(context.meterReadingIsBlackStep(custom0),true,'a sat-named patch on the black code is a black');

// Black level from a saturation series with no real black: not 21.4.
assert.equal(context.meterChartBlackLevel([red0]),0,'saturation 0% never becomes the chart black');
assert.equal(context.meterChartBlackLevel([red0,realBlack]),0.05,'real black still wins');

// A saved/snapshot baseline that holds a saturation 0% step is dropped.
assert.equal(context.meterRestoredBlackBaseline(red0),null,'stale saturation baseline dropped');
assert.equal(JSON.stringify(context.meterRestoredBlackBaseline(realBlack)),JSON.stringify(realBlack),'real baseline kept');
assert.notEqual(context.meterRestoredBlackBaseline(realBlack),realBlack,'baseline is a copy');

// Workspace "use measured black" lookups.
context.meterReadings=[red0];
assert.equal(context.meterHasSavedMeasuredBlack(),false,'no saved black from Red 0%');
assert.equal(context.meterSavedMeasuredBlackReading(),null,'no saved black reading from Red 0%');
context.meterReadings=[red0,realBlack];
assert.equal(context.meterSavedMeasuredBlackReading(),realBlack,'real black found');
console.log('PASS saturation 0% steps are not black');

// Greyscale Delta E average/max leave out the 0% step (meter noise at black).
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const dir=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(dir,'webui-app.js'),'utf8');
const ws=fs.readFileSync(path.join(dir,'webui-workspace.js'),'utf8');
const grab=(src,name,required=true)=>{
 const code=src.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(required) assert.ok(code,name+' found');
 return code||'';
};
let rows=[];
const context={
 meterColorTargetCodeRange:()=>({min:16,span:219}),
 pgThemeColor:(k,d)=>d,
 meterAutoCalResultRows:()=>rows,
};
vm.createContext(context);
for(const name of ['meterParseSaturationReading','meterReadingIsSaturationStep','meterReadingIsBlackStep']) vm.runInContext(grab(app,name),context);
for(const name of ['meterDrawDeltaSummary','meterAutoCalSummaryRows']) vm.runInContext(grab(ws,name),context);
vm.runInContext(grab(app,'meterGreySummaryDeltas',false),context);
vm.runInContext(grab(ws,'meterDrawGreyDeltaSummary',false),context);

// Level fallback: an empty ire is not black when plot_ire/stimulus say 50.
assert.equal(context.meterReadingIsBlackStep({ire:null,plot_ire:50}),false,'null ire falls back to plot_ire');
assert.equal(context.meterReadingIsBlackStep({ire:'',stimulus:50}),false,'empty ire falls back to stimulus');
assert.equal(context.meterReadingIsBlackStep({ire:null,plot_ire:0}),true,'plot_ire 0 is black');
assert.equal(context.meterReadingIsBlackStep({name:'Black'}),true,'named black');

// Chart summary over a deMap keyed by level.
const texts=[];
const ctx={fillText:t=>texts.push(t),measureText:t=>({width:t.length})};
const chart={pad:{l:0,t:10},w:100};
const deMap={0:9.0,10:0.4,50:0.2,100:0.3};
assert.equal(typeof context.meterDrawGreyDeltaSummary,'function','greyscale summary helper exists');
context.meterDrawGreyDeltaSummary(ctx,chart,deMap);
assert.match(texts.at(-1),/Min: 0\.20 {2}Avg: 0\.30 {2}Max: 0\.40/,`0% left out of min/avg/max: ${texts.at(-1)}`);
assert.match(texts.at(-1),/excl\. 0%/,'summary says 0% is excluded');
context.meterDrawGreyDeltaSummary(ctx,chart,{10:0.4,50:0.2});
assert.doesNotMatch(texts.at(-1),/excl/,'no note when there is no 0% step');
// Colour charts keep their plain summary.
context.meterDrawDeltaSummary(ctx,chart,[9,1]);
assert.match(texts.at(-1),/Avg: 5\.00/,'plain summary unchanged');

// Auto Cal summary rows drop the 0% step as well as the white reference.
rows=[{ire:0,reading:{ire:0}},{ire:50,reading:{ire:50}},{ire:100,reading:{ire:100}}];
assert.deepEqual(context.meterAutoCalSummaryRows({}).map(r=>r.ire),[50],'Auto Cal summary counts lit, non-white steps');
console.log('PASS greyscale delta E summaries exclude 0%');

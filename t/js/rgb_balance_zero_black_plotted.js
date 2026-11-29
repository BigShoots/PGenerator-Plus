// A measured 0% black that reads zero (true-black OLED, or floored) has no
// chroma, but also no colour error: its RGB balance node is drawn on the 100%
// reference line so the trace starts at 0%. A lit patch that reads zero is a
// failed read and stays off the chart.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const ws=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-workspace.js'),'utf8');
const grab=name=>{const code=ws.match(new RegExp('function '+name+'\\([^]*?\\n\\}'))?.[0];assert.ok(code,name+' found');return code;};

function run(readings){
 const lines=[];
 const anyCtx=new Proxy(function(){},{get:(t,k)=>k==='canvas'?{}:(k==='measureText'?()=>({width:10}):anyCtx),set:()=>true,apply:()=>anyCtx});
 const c={Math,Number,Object,Array,isFinite,JSON,String,
  getChartCtx:()=>anyCtx,
  meterGreyscaleRgbBalanceReference:()=>({Y:100,X:95,Z:108}),
  meterGreyRefMode:()=>'absolute',meterChartBlackLevel:()=>0,
  rgbBalance:rd=>rd.Y>0?{R:rd.bal[0],G:rd.bal[1],B:rd.bal[2]}:{R:100,G:100,B:100,noChroma:true},
  meterRgbBalancePlotIdentity:()=>'k',
  meterApplyLinearYZoom:(id,min,max)=>({min,max}),
  meterGreyscaleRotateXLabels:()=>false,meterGreyscaleChartPad:()=>({l:40,r:10,t:10,b:30}),
  meterGreyscaleChartLabel:()=>'',
  drawChartGrid:()=>({view:{x0:0,x1:1,y0:0,y1:1},pad:{l:40,t:10},w:400,h:200,toX:x=>40+400*x,toY:y=>210-200*y}),
  drawDashedLine:()=>{},meterLivePlotPublish:()=>{},meterRgbBalanceNoiseFloorAnnotationLive:()=>false,
  meterGreyCategoryChartX:(steps,idx)=>idx/(steps.length-1),
  meterRgbBalanceOffScaleDir:()=>0,
  drawLine:(ctx,chart,pts,color)=>lines.push({color,pts:pts.map(p=>p.slice())}),
  meterReadingTargetsBlack:rd=>Number(rd.ire)===0,
  meterChartFocusApply:()=>false,pgThemeColor:(n,d)=>d,pgChartFont:()=>'11px sans-serif',
  meterDrawChartYZoomHelp:()=>{},meterRgbBalanceLabel:()=>'',meterRgbBalanceFormula:()=>'absolute'
 };
 vm.createContext(c);
 vm.runInContext(grab('drawRGBChart')+';this.draw=drawRGBChart;',c);
 const map={}; readings.forEach(r=>{map[r.ire]=r;});
 c.draw(readings,readings.map(r=>({ire:r.ire,name:r.name})),map);
 return lines;
}
const step=(ire,Y,bal)=>({ire,name:ire+'%',Y,bal:bal||[100.5,99.8,99.2]});

{ // zero black on an OLED: plotted on the 100% line, trace starts at 0%
 const lines=run([step(0,0),step(50,40),step(100,100)]);
 const red=lines.find(l=>l.color==='#f44');
 assert.ok(red,'trace drawn');
 assert.equal(red.pts.length,3,'0% black is part of the trace');
 assert.equal(red.pts[0][0],0,'first point is the 0% column');
 const refY=(100-95)/(105-95);
 assert.ok(Math.abs(red.pts[0][1]-refY)<1e-9,'0% node sits on the 100% reference line');
 const green=lines.find(l=>l.color==='#4caf50'),blue=lines.find(l=>l.color==='#42a5f5');
 assert.ok(Math.abs(green.pts[0][1]-refY)<1e-9&&Math.abs(blue.pts[0][1]-refY)<1e-9,'all three channels start on the reference line');
}
{ // a lit patch that reads zero is a failed read: not plotted
 const lines=run([step(0,0.05),step(10,0),step(50,40),step(100,100)]);
 const red=lines.find(l=>l.color==='#f44');
 assert.equal(red.pts.length,3,'zero-reading 10% patch is skipped');
 assert.ok(!red.pts.some(p=>Math.abs(p[0]-1/3)<1e-9),'no node at the failed 10% column');
}
{ // a black with real light keeps its measured balance
 const lines=run([step(0,0.05,[103,99,97]),step(100,100)]);
 const red=lines.find(l=>l.color==='#f44');
 assert.ok(red.pts[0][1]!==(100-95)/(105-95),'measured black balance is used, not the reference line');
}
console.log('PASS rgb balance zero black plotted');

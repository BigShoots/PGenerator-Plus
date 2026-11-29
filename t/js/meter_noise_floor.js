// RGB balance meter noise: the connected meter's repeatability, modelled as
// sigma(Y) = a + b*Y per meter family and converted to the plotted units of
// each RGB balance view, refined in Measured mode from repeat-read bursts.
// Covers the model -> L* conversion with concrete numbers, meter selection,
// low-light averaging, the Measured-mode rules (burst of 4, warm-up drop,
// MAD, per-channel, never below the model), saved-setting migration, and that
// the drawn whiskers and the 'within noise' test use the same half-widths.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const root=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(root,'webui-app.js'),'utf8');
const ws=fs.readFileSync(path.join(root,'webui-workspace.js'),'utf8');
const body=fs.readFileSync(path.join(root,'webui-body.html'),'utf8');
const close=(actual,expected,tol,label)=>assert.ok(Math.abs(actual-expected)<=tol,`${label}: ${actual} != ${expected} (tol ${tol})`);

// Top-level functions end at the first column-0 closing brace.
const grab=(src,name)=>{
 const m=src.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'));
 assert.ok(m,name+' found');
 return m[0];
};
const constOf=(src,name)=>{
 const m=src.match(new RegExp('^const '+name+'=[^;]*?;','m'));
 assert.ok(m,'const '+name+' found');
 return m[0];
};

const APP_FNS=['ynToLstar','meterNoiseModelKey','meterActiveNoiseModel','meterNoiseAveragedReads','meterModelSigmaY',
 'meterLstarSlope','meterRgbBalanceModelNoise','meterRgbBalanceNoiseSource','meterNormalizeSavedNoiseSource',
 'meterRgbBalanceNoiseFloorActive','meterRgbBalanceNoiseFloorAnnotationLive','meterFormatNoiseFloorValue',
 'meterRgbBalanceWithinNoise','meterRgbBalanceNoiseFlags','meterRgbBalanceNoiseNote','meterRgbBalanceNoiseMax',
 'meterRgbBalanceNoiseWhiskers','meterRgbBalanceNoiseBand','meterRobustSigma','meterStepNoiseSigma',
 'meterNoiseHistoryStore','meterStepNoiseKey','meterRecordReadingNoise','meterUpdateNoiseFloorModeStatus'];
const CONSTS=['METER_NOISE_K','METER_NOISE_MODELS','METER_NOISE_HISTORY_MAX','METER_NOISE_MIN_BURST','METER_NOISE_BURST_GAP_MS'];

function sandbox(){
 const els={};
 const c={Math,Number,Object,Array,String,JSON,Map,isFinite,
  Date:{now:()=>c.__now},
  __now:1e6,
  document:{getElementById:id=>els[id]||null},
  els,
  meter:null,
  meterSimulatedActive:false,
  lowLight:null,
  meterSelectedMeasurementMeter:()=>c.meter,
  meterLowLightReadState:()=>c.lowLight,
  meterReadingIsGreyscale:()=>true,
  meterReadingIsRealMeasurement:()=>true,
  meterSyncNoiseAnalysisContext:()=>{},
  meterStepNameKey:s=>s&&s.name||'',
  // Measured-mode re-derivation is unit-tested through its contract: each
  // stored sample re-derives to plotted deviations [R,G,B]-100. The fixture
  // carries them on the sample (sample.X encodes an index into devs).
  devs:[],
  meterNoiseSampleDeviation:s=>c.devs[s.X]||null
 };
 vm.createContext(c);
 vm.runInContext(CONSTS.map(n=>constOf(app,n)).join('\n')+'\nlet meterNoiseHistory=null;\nlet meterNoiseLastKey="";\n'
  +APP_FNS.map(n=>grab(app,n)).join('\n')
  +'\nthis.api={'+APP_FNS.join(',')+',K:METER_NOISE_K,MODELS:METER_NOISE_MODELS,MIN_BURST:METER_NOISE_MIN_BURST,GAP:METER_NOISE_BURST_GAP_MS,'
  +'reset:()=>{meterNoiseHistory=null;meterNoiseLastKey="";}};',c);
 c.setSource=v=>{els.meterNoiseFloorMode={value:v};};
 c.setSource('auto');
 return c;
}

// ---------------------------------------------------------------------------
// 1. dL*/dYn matches the derivative of the page's own ynToLstar.
{
 const c=sandbox(),A=c.api;
 close(A.meterLstarSlope(0.0005),903.2963,1e-9,'slope below the CIE knee');
 close(A.meterLstarSlope(0.2),(116/3)*Math.pow(0.2,-2/3),1e-12,'slope above the knee');
 close(A.meterLstarSlope(0.008856451679),903.2963,0.05,'slope continuous at the knee');
 for(const y of [0.0003,0.004,0.02,0.18,0.5,0.9]){
  const h=y*1e-6, fd=(A.ynToLstar(y+h)-A.ynToLstar(y-h))/(2*h);
  close(A.meterLstarSlope(y),fd,fd*1e-5,'slope equals d(ynToLstar)/dYn at '+y);
 }
 close(A.meterLstarSlope(-0.001),903.2963,1e-9,'negative channel uses |Yn|');
}

// ---------------------------------------------------------------------------
// 2. Meter identity -> model family.
{
 const c=sandbox(),A=c.api,k=(name,usb,type)=>A.meterNoiseModelKey({name,usb_id:usb||null,meter_type:type||''},false);
 assert.equal(k('X-Rite i1 DisplayPro, ColorMunki Display','0765:5020'),'i1d3');
 assert.equal(k('Calibrite Display Plus HL'),'i1d3');
 assert.equal(k('ColorChecker Display Pro'),'i1d3');
 assert.equal(k('OEM colorimeter','0765:5020'),'i1d3','i1d3 USB id wins over an unknown name');
 assert.equal(k('Datacolor SpyderX','085c:0a00'),'spyder');
 assert.equal(k('Datacolor Spyder5'),'spyder');
 assert.equal(k('GretagMacbeth i1 Pro','0971:2000'),'i1pro');
 assert.equal(k('X-Rite i1 Pro 2'),'i1pro');
 assert.equal(k('X-Rite i1 Pro 3'),'i1pro');
 assert.equal(k('X-Rite ColorMunki'),'colormunki','ColorMunki spectro is not the ColorMunki Display');
 assert.equal(k('Klein K-10'),'klein');
 assert.equal(k('JETI specbos 1211'),'refspectro');
 assert.equal(k('Konica Minolta CS-2000'),'refspectro');
 assert.equal(k('Simulated Meter',null,'colorimeter'),'simulated');
 assert.equal(k('Mystery Box',null,'spectro'),'spectro');
 assert.equal(k('Mystery Box',null,'colorimeter'),'colorimeter');
 assert.equal(k('Mystery Box'),'generic');
 assert.equal(A.meterNoiseModelKey(null,false),'generic');
 assert.equal(A.meterNoiseModelKey({name:'X-Rite i1 DisplayPro'},true),'simulated','simulated session wins');
 c.meter={name:'X-Rite i1 Pro 2',usb_id:'0971:2000'};
 assert.equal(A.meterActiveNoiseModel().key,'i1pro','active model follows the measurement meter');
 c.meterSimulatedActive=true;
 assert.equal(A.meterActiveNoiseModel().key,'simulated','simulated meter on port 99 uses its own model');
 // Every family is documented with a sane order of magnitude.
 for(const [key,m] of Object.entries(A.MODELS)){
  assert.ok(m.a>0&&m.a<=0.05&&m.b>0&&m.b<=0.01&&m.label&&m.short,'model '+key+' is complete and plausible');
 }
 assert.ok(A.MODELS.i1d3.a<A.MODELS.spyder.a&&A.MODELS.spyder.a<A.MODELS.i1pro.a,'colorimeter < Spyder < spectro dark noise');
 assert.equal(A.K,2,'k=2 coverage');
}

// ---------------------------------------------------------------------------
// 3. Model -> plotted units with concrete numbers.
{
 const c=sandbox(),A=c.api;
 const i1d3=A.MODELS.i1d3,i1pro=A.MODELS.i1pro;
 const bal=(Y,W,gain,lin)=>({R:100,G:100,B:100,gain,noiseBasis:{kind:'lstar',Y,whiteY:W,lin:lin||[Y/W,Y/W,Y/W]}});
 // i1d3 on a 0.05 cd/m2 black against a 100 cd/m2 white: a few hundredths
 // of an L* point before gain, not the old +/-0.5.
 const black=A.meterRgbBalanceModelNoise(bal(0.05,100,1),i1d3,1);
 const want=2*903.2963*(0.002+0.0025*0.05)/100;
 close(black[0],want,1e-12,'i1d3 black band (pre-gain)');
 close(black[0],0.0384,0.0001,'i1d3 black band is ~0.038 L*');
 assert.ok(black[0]<0.06&&black[0]>0.02,'a few hundredths of L*');
 assert.deepEqual(black.map(v=>+v.toFixed(12)),[black[0],black[0],black[0]].map(v=>+v.toFixed(12)),'neutral black: equal channels');
 // Perceptual: the plotted value got the shadow gain, so does its noise.
 close(A.meterRgbBalanceModelNoise(bal(0.05,100,20),i1d3,1)[0],want*20,1e-12,'shadow gain applied to the band');
 // Mid grey (20 cd/m2 of 100): relative term dominates.
 close(A.meterRgbBalanceModelNoise(bal(20,100,1),i1d3,1)[0],2*(116/3)*Math.pow(0.2,-2/3)*(0.002+0.0025*20)/100,1e-12,'i1d3 mid grey');
 // Spectro at the same black is an order of magnitude worse.
 const sp=A.meterRgbBalanceModelNoise(bal(0.05,100,1),i1pro,1)[0];
 close(sp,2*903.2963*(0.03+0.004*0.05)/100,1e-12,'i1Pro black band');
 assert.ok(sp>10*black[0],'spectro black noise >10x the i1d3');
 // Per-channel: an off-balance channel uses its own slope.
 const off=A.meterRgbBalanceModelNoise(bal(20,100,1,[0.2,0.2,0.1]),i1d3,1);
 close(off[2]/off[0],Math.pow(0.1/0.2,-2/3),1e-12,'blue at half the level has its own dL*/dYn');
 // HDR: Yn is relative to whatever white the chart normalized by.
 const hdr=A.meterRgbBalanceModelNoise(bal(1,1000,1),i1d3,1)[0];
 close(hdr,2*903.2963*(0.002+0.0025*1)/1000,1e-12,'HDR uses the 1000-nit white reference');
 // Chromaticity (HCFR) view: plain percent, k*sigma/Y*100.
 const pct=A.meterRgbBalanceModelNoise({R:100,G:100,B:100,noiseBasis:{kind:'pct',Y:0.05}},i1d3,1);
 close(pct[1],2*(0.002+0.0025*0.05)/0.05*100,1e-12,'chromaticity view percent at black');
 const pctW=A.meterRgbBalanceModelNoise({R:100,G:100,B:100,noiseBasis:{kind:'pct',Y:100}},i1d3,1);
 close(pctW[0],2*(0.002+0.25)/100*100,1e-12,'chromaticity view percent at white (~0.5%)');
 // No basis / no light: no band.
 assert.equal(A.meterRgbBalanceModelNoise({R:100,G:100,B:100,noChroma:true},i1d3,1),null);
 assert.equal(A.meterRgbBalanceModelNoise({R:100,G:100,B:100,noiseBasis:{kind:'lstar',Y:0,whiteY:100,lin:[0,0,0]}},i1d3,1),null);
}

// ---------------------------------------------------------------------------
// 4. Low Light Handler averaging divides sigma by sqrt(N) below the trigger.
{
 const c=sandbox(),A=c.api;
 assert.equal(A.meterNoiseAveragedReads(0.1),1,'no low-light state: single read');
 c.lowLight={enabled:true,mode:'aaa',trigger:5};
 assert.equal(A.meterNoiseAveragedReads(0.1),5,'5 reads below the trigger');
 assert.equal(A.meterNoiseAveragedReads(10),1,'single read above the trigger');
 c.lowLight={enabled:true,mode:'a',trigger:5};
 assert.equal(A.meterNoiseAveragedReads(1),2);
 c.lowLight={enabled:false,mode:'off',trigger:0};
 assert.equal(A.meterNoiseAveragedReads(0.1),1);
 close(A.meterModelSigmaY(0.05,A.MODELS.i1d3,4),(0.002+0.0025*0.05)/2,1e-15,'sigma/sqrt(4)');
 c.lowLight={enabled:true,mode:'aa',trigger:5};
 c.meter={name:'X-Rite i1 DisplayPro'};
 const band=A.meterRgbBalanceNoiseBand({R:100,G:100,B:100,gain:1,noiseBasis:{kind:'lstar',Y:0.05,whiteY:100,lin:[0.0005,0.0005,0.0005]}},null);
 close(band.R,2*903.2963*(0.002+0.0025*0.05)/Math.sqrt(3)/100,1e-12,'band reflects 3 averaged reads');
 assert.equal(band.reads,3);
 assert.match(A.meterRgbBalanceNoiseNote(band),/3 reads averaged/);
}

// ---------------------------------------------------------------------------
// 5. Measured mode: bursts, warm-up drop, MAD, per-channel, model floor.
{
 const c=sandbox(),A=c.api;
 c.meter={name:'X-Rite i1 DisplayPro'};
 c.setSource('measured');
 const balAt=()=>({R:100,G:100,B:100,gain:1,noiseBasis:{kind:'lstar',Y:20,whiteY:100,lin:[0.2,0.2,0.2]}});
 const model=A.meterRgbBalanceModelNoise(balAt(),A.MODELS.i1d3,1)[0];
 const step={name:'20%'};
 let ts=0;
 const read=(key,dev)=>{ c.devs.push(dev); ts++; c.__now+=1000; A.meterRecordReadingNoise({X:c.devs.length-1,Y:20,Z:1,timestamp:ts},{name:key}); };
 // Fewer than MIN_BURST reads: model only.
 read('20%',[5,0,0]); read('20%',[0.3,0,0]); read('20%',[-0.3,0,0]);
 assert.equal(A.MIN_BURST,4,'a burst needs 4 reads');
 assert.equal(A.meterStepNoiseSigma('20%'),null,'3 reads: no measured sigma');
 let band=A.meterRgbBalanceNoiseBand(balAt(),step);
 assert.equal(band.source,'model','n<4 falls back to the model');
 close(band.R,model,1e-12,'model half-width');
 // Fourth read completes the burst; the first (warm-up, +5) is dropped.
 read('20%',[0.1,0,0]);
 const s=A.meterStepNoiseSigma('20%');
 assert.equal(s.n,3,'first read dropped as warm-up');
 const devsR=[0.3,-0.3,0.1].sort((a,b)=>a-b),med=devsR[1];
 const mad=[...devsR.map(x=>Math.abs(x-med))].sort((a,b)=>a-b)[1];
 close(s.sigma[0],1.4826*mad,1e-12,'R sigma is 1.4826*MAD of the used reads');
 assert.equal(s.sigma[1],0,'per-channel: G has no spread');
 band=A.meterRgbBalanceNoiseBand(balAt(),step);
 assert.equal(band.source,'measured');
 close(band.R,Math.max(model,2*1.4826*mad),1e-12,'R uses measured k*sigma');
 close(band.G,model,1e-12,'G never below the model');
 assert.ok(band.R>band.G,'per-channel, not max-of-channels');
 assert.match(A.meterRgbBalanceNoiseNote(band),/^measured n=3, k=2$/);
 // One wild read barely moves a MAD estimate.
 read('20%',[0.2,0,0]); read('20%',[-0.1,0,0]);
 const before=A.meterStepNoiseSigma('20%').sigma[0];
 read('20%',[40,0,0]);
 const after=A.meterStepNoiseSigma('20%').sigma[0];
 assert.ok(after<before*2,'robust against a glitch read ('+before+' -> '+after+')');
 // Tiny spread stays at the model and says so.
 A.reset(); c.devs=[];
 for(let i=0;i<6;i++) read('20%',[1e-4*(i%2),0,0]);
 band=A.meterRgbBalanceNoiseBand(balAt(),step);
 assert.equal(band.source,'measured');
 assert.ok(band.atModel,'measured below the model is clamped to it');
 close(band.R,model,1e-12,'floor >= model');
 assert.match(A.meterRgbBalanceNoiseNote(band),/not below the i1D3 model/);
 // Reading another step ends the burst: interleaved series reads never
 // form a measured floor (their spread is drift).
 A.reset(); c.devs=[];
 for(let i=0;i<5;i++){ read('20%',[0.5*(i%2),0,0]); read('30%',[0,0,0]); }
 assert.equal(A.meterStepNoiseSigma('20%'),null,'interleaved reads: one-read bursts only');
 assert.equal(A.meterNoiseHistoryStore().get('20%').vals.length,1,'burst restarted on the step change');
 // A long pause also starts a new burst.
 A.reset(); c.devs=[];
 for(let i=0;i<3;i++) read('20%',[0.1*i,0,0]);
 c.__now+=A.GAP+1;
 read('20%',[0,0,0]);
 assert.equal(A.meterNoiseHistoryStore().get('20%').vals.length,1,'gap > burst window restarts the burst');
 assert.equal(A.meterStepNoiseSigma('20%'),null);
 // Re-delivery of the same reading (same XYZ + timestamp) is not a new read.
 A.reset(); c.devs=[[0,0,0]];
 for(let i=0;i<5;i++) A.meterRecordReadingNoise({X:0,Y:20,Z:1,timestamp:7},{name:'20%'});
 assert.equal(A.meterNoiseHistoryStore().get('20%').vals.length,1,'poll re-delivery collapsed');
 // Ring roll-over: once the warm-up read has rolled out nothing else is dropped.
 A.reset(); c.devs=[];
 for(let i=0;i<20;i++) read('20%',[0.01*(i%3),0,0]);
 const roll=A.meterStepNoiseSigma('20%');
 assert.equal(roll.n,16,'all kept samples used after the warm-up rolled out');
 // Auto ignores measured history.
 c.setSource('auto');
 assert.equal(A.meterRgbBalanceNoiseBand(balAt(),step).source,'model','Auto uses the model only');
 c.setSource('off');
 assert.equal(A.meterRgbBalanceNoiseBand(balAt(),step),null,'Off: no band');
 assert.equal(A.meterRgbBalanceNoiseFloorAnnotationLive(),false);
}

// ---------------------------------------------------------------------------
// 6. Saved settings migration and persistence.
{
 const c=sandbox(),A=c.api,m=A.meterNormalizeSavedNoiseSource;
 assert.equal(m(undefined,'flat'),'auto','legacy flat (with or without a number) -> Auto');
 assert.equal(m(undefined,undefined),'auto','no saved value -> Auto');
 assert.equal(m(null,'empirical'),'measured','legacy Empirical -> Measured');
 assert.equal(m('off','empirical'),'off','new key wins over legacy');
 assert.equal(m(' Measured ',''),'measured');
 assert.equal(m('garbage','flat'),'auto');
 const load=grab(app,'meterLoadColorPrefs'),save=grab(app,'meterSaveColorPrefs');
 assert.match(load,/setVal\('meterNoiseFloorMode', meterNormalizeSavedNoiseSource\(p\.rgb_noise_source,p\.rgb_noise_mode\)\)/,'load migrates through the normalizer');
 assert.match(save,/rgb_noise_source: v\('meterNoiseFloorMode'\)/,'save writes the new key');
 assert.doesNotMatch(save,/rgb_noise_floor|rgb_noise_mode/,'legacy keys are dropped on the next save');
 assert.equal(A.meterRgbBalanceNoiseSource(),'auto');
 c.els.meterNoiseFloorMode={value:'flat'};
 assert.equal(A.meterRgbBalanceNoiseSource(),'auto','unknown select value reads as Auto');
}

// ---------------------------------------------------------------------------
// 7. The drawn whisker is the within-noise test.
{
 const c=sandbox(),A=c.api;
 const band={R:0.12,G:0.12,B:0.12};
 let w=A.meterRgbBalanceNoiseWhiskers(band,40);
 assert.equal(w.length,1,'equal channels: one neutral whisker');
 assert.equal(w[0].ch,'N');
 assert.equal(w[0].half,0.12);
 // Binary-exact half-widths so 100+half-100 === half (the boundary is inclusive).
 const uneven={R:0.5,G:0.125,B:0.125};
 w=A.meterRgbBalanceNoiseWhiskers(uneven,40);
 assert.equal(JSON.stringify(w.map(x=>[x.ch,x.half])),JSON.stringify([['R',0.5],['G',0.125],['B',0.125]]),'per-channel whiskers carry each channel band');
 // Within a pixel the bars merge; the merged bar is the widest channel.
 w=A.meterRgbBalanceNoiseWhiskers({R:0.1201,G:0.12,B:0.12},40);
 assert.equal(w.length,1);
 for(const [ch,i] of [['R',0],['G',1],['B',2]]){
  const half=uneven[ch];
  const bal={R:100,G:100,B:100};
  bal[ch]=100+half;
  assert.equal(A.meterRgbBalanceNoiseFlags(bal,uneven)[i],true,ch+' on the whisker end is within noise');
  bal[ch]=100+half+1e-6;
  assert.equal(A.meterRgbBalanceNoiseFlags(bal,uneven)[i],false,ch+' just past the whisker end is not');
  bal[ch]=100-half;
  assert.equal(A.meterRgbBalanceNoiseFlags(bal,uneven)[i],true,ch+' lower whisker end');
 }
 assert.equal(A.meterRgbBalanceWithinNoise(100,0),false,'no band, no flag');
 assert.equal(A.meterRgbBalanceWithinNoise(NaN,1),false);
 // Formatter: small half-widths keep two significant figures.
 assert.equal(A.meterFormatNoiseFloorValue(0.03838),'0.038');
 assert.equal(A.meterFormatNoiseFloorValue(0.5),'0.50');
 assert.equal(A.meterFormatNoiseFloorValue(12.34),'12.3');
 assert.equal(A.meterFormatNoiseFloorValue(0),'0');
}

// ---------------------------------------------------------------------------
// 8. Chart: whisker pixels match the band, and the axis cap.
{
 const strokes=[];let path=[];
 const ctx=new Proxy({},{get:(t,k)=>{
  if(k==='moveTo'||k==='lineTo') return (x,y)=>path.push([k,x,y]);
  if(k==='beginPath') return ()=>{path=[];};
  if(k==='stroke') return ()=>strokes.push({color:t.strokeStyle,path:path.slice()});
  if(k==='measureText') return ()=>({width:10});
  if(k in t) return t[k];
  return ()=>{};
 },set:(t,k,v)=>{t[k]=v;return true;}});
 let zoomArgs=null;
 const yMin=95,yMax=105;
 const chart={view:{x0:0,x1:1,y0:0,y1:1},pad:{l:40,t:10},w:400,h:200,toX:x=>40+400*x,toY:y=>210-200*y};
 const c={Math,Number,Object,Array,isFinite,JSON,String,
  pgThemeColor:(n,d)=>d,
  meterGreyCategoryChartX:(steps,idx)=>idx/(steps.length-1),
  meterRgbBalanceNoiseWhiskers:null,
  getChartCtx:()=>ctx,
  meterGreyscaleRgbBalanceReference:()=>({Y:100,X:95,Z:108}),
  meterGreyRefMode:()=>'relative',meterChartBlackLevel:()=>0,
  rgbBalance:rd=>({R:rd.bal[0],G:rd.bal[1],B:rd.bal[2],gain:1,noiseBasis:{}}),
  meterRgbBalancePlotIdentity:()=>'k',
  meterApplyLinearYZoom:(id,min,max)=>{zoomArgs=[min,max];return {min,max};},
  meterGreyscaleRotateXLabels:()=>false,meterGreyscaleChartPad:()=>({l:40,r:10,t:10,b:30}),
  meterGreyscaleChartLabel:()=>'',
  drawChartGrid:()=>chart,
  drawDashedLine:()=>{},meterLivePlotPublish:()=>{},
  meterRgbBalanceNoiseFloorAnnotationLive:()=>true,
  meterRgbBalanceNoiseBand:(bal,rd)=>rd.band||null,
  meterRgbBalanceNoiseMax:b=>Math.max(b.R,b.G,b.B),
  meterRgbBalanceOffScaleDir:()=>0,drawLine:()=>{},meterReadingTargetsBlack:()=>false,meterChartFocusApply:()=>false
 };
 vm.createContext(c);
 vm.runInContext(grab(app,'meterRgbBalanceNoiseWhiskers')+'\n'+grab(ws,'meterDrawRgbBalanceNoiseWhiskers')+'\n'+grab(ws,'drawRGBChart')
  +';this.draw=drawRGBChart;this.whiskers=meterDrawRgbBalanceNoiseWhiskers;',c);
 // Direct whisker draw: the stroke spans exactly 100 +/- half in pixels.
 const steps=[{ire:0},{ire:50},{ire:100}];
 const bands={0:{R:0.8,G:0.8,B:0.8,k:2,short:'i1D3',source:'model'},50:{R:0.6,G:0.2,B:0.2,k:2,short:'i1D3',source:'measured'}};
 c.whiskers(ctx,chart,steps,bands,yMin,yMax);
 const toPx=v=>chart.toY((v-yMin)/(yMax-yMin));
 const vertical=strokes.map(s=>s.path.filter(p=>p[0]==='moveTo').length?s:null).filter(Boolean);
 const spans=vertical.map(s=>{const m=s.path[0],l=s.path[1];return {x:m[1],top:m[2],bottom:l[2],color:s.color};});
 const at0=spans.filter(s=>Math.abs(s.x-40)<1e-9);
 assert.equal(at0.length,1,'0% IRE: one neutral whisker');
 close(at0[0].top,toPx(100.8),1e-9,'neutral whisker top = 100 + band');
 close(at0[0].bottom,toPx(99.2),1e-9,'neutral whisker bottom = 100 - band');
 const at50=spans.filter(s=>Math.abs(s.x-240)<=3.0001);
 assert.equal(at50.length,3,'50% IRE: one whisker per channel when widths differ');
 const red=at50.find(s=>s.color==='#f44');
 close(red.top,toPx(100.6),1e-9,'red whisker = red band');
 close(at50.find(s=>s.color==='#4caf50').top,toPx(100.2),1e-9,'green whisker = green band');
 // Axis: a tiny band leaves the +/-5 axis alone; a huge one is capped at 2x.
 const rd=(ire,bal,band)=>({ire,name:ire+'%',Y:1,bal,band});
 const run=(band)=>{const r=[rd(0,[100.5,99.8,99.2],band),rd(50,[100.2,100,99.9],band),rd(100,[100,100,100],band)];
  const map={};r.forEach(x=>{map[x.ire]=x;});c.draw(r,r.map(x=>({ire:x.ire})),map);return zoomArgs;};
 assert.deepEqual(run({R:0.04,G:0.04,B:0.04}),[95,105],'sub-pixel noise does not change the axis');
 assert.deepEqual(run({R:7,G:7,B:7}),[92,108],'noise widens the axis to fit (7*1.1 -> 8)');
 assert.deepEqual(run({R:60,G:60,B:60}),[90,110],'noise can at most double the data axis');
 assert.deepEqual(run(null),[95,105],'no band, no change');
}

// ---------------------------------------------------------------------------
// 9. UI: the three-way source select replaced the flat L* floor.
{
 assert.match(body,/<select id="meterNoiseFloorMode"[^>]*onchange="meterOnNoiseFloorModeChange\(\)"/);
 assert.match(body,/<option value="auto" selected>Auto \(meter model\)<\/option>\s*<option value="measured">Measured<\/option>\s*<option value="off">Off<\/option>/);
 for(const gone of ['id="meterRgbBalanceNoiseFloor"','noise-floor-preset','meterRgbBalanceNoiseFloorClear','meterRgbBalanceNoiseFloorHint','meterApplyNoiseFloorPreset']){
  assert.ok(!body.includes(gone)&&!app.includes(gone)&&!ws.includes(gone),'removed: '+gone);
 }
 // The live bars and LG columns read the band the chart draws.
 assert.match(grab(app,'meterLiveRgbData'),/meterRgbBalanceNoiseBand\(bal,reading\)/);
 assert.match(grab(app,'meterLiveRgbData'),/bal\.noise=meterRgbBalanceNoiseFlags\(bal,band\)/);
 assert.match(grab(app,'meterRgbDeltasForLive'),/floor:band\?band\.R:0/);
 assert.match(grab(ws,'drawRGBChart'),/meterRgbBalanceNoiseBand\(balMap\[ire\],readingMap\?readingMap\[ire\]:null\)/);
 assert.match(grab(ws,'chartHandleHover'),/meterRgbBalanceNoiseBand\(bal,rd\)/);
 // Status chip names the live source.
 const c=sandbox(),A=c.api;
 c.els.meterNoiseFloorModeStatus={style:{},textContent:'',title:''};
 c.meter={name:'Datacolor SpyderX',usb_id:'085c:0a00'};
 A.meterUpdateNoiseFloorModeStatus();
 assert.equal(c.els.meterNoiseFloorModeStatus.textContent,'· Spyder model');
 c.setSource('off');
 A.meterUpdateNoiseFloorModeStatus();
 assert.equal(c.els.meterNoiseFloorModeStatus.style.display,'none','Off hides the chip');
}

console.log('PASS meter noise floor');

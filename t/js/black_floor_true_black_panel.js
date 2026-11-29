// The 0.02 cd/m2 black floor zeroes a 0% reading only on panels that can
// emit no light (OLED class, plasma, CRT). On an LCD / LED the small black is
// a real measurement: zeroing it reported infinite contrast and left the 0%
// RGB balance point with no chroma, so it was never plotted.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const app=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-app.js'),'utf8');
const grab=name=>{const code=app.match(new RegExp('function '+name+'\\([^]*?\\n\\}'))?.[0];assert.ok(code,name+' found');return code;};

function sandbox(displayType,ccss){
 const c={Math,Number,String,isFinite,
  document:{getElementById:id=>id==='meterDisplayType'?{value:displayType}:null},
  getCcssOverride:()=>ccss||'',
  meterReadingTargetsBlack:rd=>Number(rd.ire)===0};
 vm.createContext(c);
 vm.runInContext(app.match(/const METER_BLACK_FLOOR_NITS=[^;]+;/)[0]+'\n'
  +grab('meterDisplayIsTrueBlackPanel')+'\n'+grab('meterNormalizeMeasuredReading')
  +';this.norm=meterNormalizeMeasuredReading;this.trueBlack=meterDisplayIsTrueBlackPanel;',c);
 return c;
}
const black=(Y)=>({ire:0,name:'0%',X:Y*0.95,Y:Y,Z:Y*1.09});

{ // LED / LCD: a real 0.012 black is kept and keeps its chromaticity
 const c=sandbox('wled','');
 assert.equal(c.trueBlack(),false,'White LED is not a true-black panel');
 const rd=c.norm(black(0.012));
 assert.ok(rd.Y>0&&Math.abs(rd.Y-0.012)<1e-12,'LED black luminance is kept');
 assert.ok(rd.x>0&&rd.y>0,'LED black keeps chromaticity, so RGB balance has something to plot');
 assert.equal(rd.true_black_panel,0,'decision stamped on the reading');
}
{ // OLED: the same reading is ambient leakage and snaps to zero
 const c=sandbox('oled_wrgb','');
 const rd=c.norm(black(0.012));
 assert.equal(rd.Y,0,'OLED black at or under the floor is zero');
 assert.equal(rd.raw_Y,0.012,'raw value kept for diagnostics');
}
{ // a WRGB OLED CCSS selected on a generic type also counts
 const c=sandbox('wled','ccss_lg_c2_(wrgb_oled)_-_jeti_1501_hires_2nm.ccss');
 assert.equal(c.trueBlack(),true,'an OLED-named CCSS marks a true-black panel');
 assert.equal(c.norm(black(0.01)).Y,0,'zeroed under an OLED CCSS');
}
for(const t of ['plasma','crt','qdoled_samsung','amoled']){
 assert.equal(sandbox(t,'').trueBlack(),true,t+' is a true-black panel');
}
{ // the generic custom upload has no known technology: keep the reading
 const c=sandbox('custom','');
 assert.equal(c.trueBlack(),false,'custom upload is not assumed to be OLED');
 assert.ok(c.norm(black(0.015)).Y>0,'custom black kept');
}
{ // only the 0% patch is affected; a dim grey on OLED is untouched
 const c=sandbox('oled_wrgb','');
 const rd=c.norm({ire:5,name:'5%',X:0.009,Y:0.01,Z:0.011});
 assert.ok(rd.Y>0,'non-black patch never floored');
}
{ // OLED black above the floor is a real raised black and is kept
 const c=sandbox('oled_wrgb','');
 assert.ok(c.norm(black(0.05)).Y>0,'black above 0.02 kept on OLED');
}
{ // a stamped reading keeps its own decision when the selection changes
 const c=sandbox('oled_wrgb','');
 const rd=black(0.012); rd.true_black_panel=0;
 assert.ok(c.norm(rd).Y>0,'reading measured on an LED stays non-zero after switching to OLED');
}
console.log('PASS black floor true-black panels');

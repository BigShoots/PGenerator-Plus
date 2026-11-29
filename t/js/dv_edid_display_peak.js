// Dolby Vision display peak from the EDID (caps.dv_vsvdb): the DV card shows
// it, warns when Max Luma differs or the transport is not declared, offers a
// button to use it, and picking Dolby Vision replaces only the factory
// Max/Min Luma (1000 / 0.005) with it.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const root=path.join(__dirname,'../../usr/share/PGenerator/');
const app=fs.readFileSync(root+'webui-app.js','utf8');
const body=fs.readFileSync(root+'webui-body.html','utf8');
const grab=name=>{const code=app.match(new RegExp('function '+name+'\\([^]*?\\n\\}'))?.[0];assert.ok(code,name+' found');return code;};

// markup: hidden until a block is known, with the help tip and the button
assert.match(body,/<div class="dv-display" id="dvDisplayInfo" hidden>/,'display info starts hidden');
assert.match(body,/<span class="meter-help-tip" tabindex="0" title="From the Dolby Vision block in the display's EDID\./,'explanation lives in the ? tip');
assert.match(body,/id="dvUseDisplayBtn" onclick="pgDvUseDisplayValues\(\)">Use display peak &amp; black</,'use-display button');
assert.match(body,/<ul class="dv-display-warn" id="dvDisplayWarn" hidden><\/ul>/,'warning list starts hidden');

const el=id=>{const e={id,hidden:false,disabled:false,value:'',textContent:'',children:[],events:[],
 set innerHTML(v){this.children=[];},appendChild(c){this.children.push(c);},
 dispatchEvent(ev){this.events.push(ev.type);}};return e;};
const els={};
['dvDisplayInfo','dvDisplayFacts','dvDisplayWarn','dvUseDisplayBtn','dv_max_luma','dv_min_luma','dv_transport'].forEach(id=>els[id]=el(id));
const toasts=[];
const c={Number,String,Math,JSON,
 document:{getElementById:id=>els[id]||null,createElement:()=>({textContent:''})},
 Event:function(type){this.type=type;},
 getVal:id=>els[id]?els[id].value:'',
 dvTransportDefaults:t=>({dv_transport:t==='lldv'?'lldv':'standard'}),
 toast:m=>toasts.push(m),caps:null};
vm.createContext(c);
vm.runInContext(['pgDvDisplayBlock','pgDvDisplayMinLuma','pgDvLumaIsFactory','pgDvLumaMatchesDisplay',
 'pgRenderDvDisplayInfo','pgDvSetDisplayValues','pgDvUseDisplayValues'].map(grab).join('\n')
 +'\n'+app.match(/const PG_DV_FACTORY_LUMA=\{max:1000,min:0\.005\};/)[0]
 +'\nthis.api={pgDvDisplayBlock,pgDvLumaIsFactory,pgRenderDvDisplayInfo,pgDvSetDisplayValues,pgDvUseDisplayValues};',c);
const A=c.api;
const c2={version:2,max_nits:896,min_nits:0.000636647,interface:'Standard + Low-Latency',standard:1,low_latency:1};

// no block: hidden, nothing offered
els.dv_max_luma.value='1000';els.dv_min_luma.value='0.005';els.dv_transport.value='lldv';
A.pgRenderDvDisplayInfo();
assert.equal(els.dvDisplayInfo.hidden,true,'hidden without a block');
c.caps={dv_vsvdb:{error:'short',version:2}};
assert.equal(A.pgDvDisplayBlock(),null,'a malformed block is ignored');

// the C2's block at factory values
c.caps={dv_vsvdb:c2};
A.pgRenderDvDisplayInfo();
assert.equal(els.dvDisplayInfo.hidden,false,'shown with a block');
assert.equal(els.dvDisplayFacts.textContent,'Display (EDID): peak 896 cd/m² · black 0.0006 cd/m² · Standard + Low-Latency','facts line');
assert.equal(els.dvDisplayWarn.hidden,false,'factory 1000 differs from the peak: warned');
assert.match(els.dvDisplayWarn.children[0].textContent,/Max Luma \(1,000\) is not the display’s peak \(896 cd\/m²\).*Low Latency codes above the peak are clipped/,'LLDV warning names the clipping');
assert.equal(els.dvUseDisplayBtn.disabled,false,'button offered');
assert.equal(A.pgDvLumaIsFactory(),true,'1000 / 0.005 are the factory values');

// use the display values
A.pgDvUseDisplayValues();
assert.equal(els.dv_max_luma.value,'896','Max Luma set to the peak');
assert.equal(els.dv_min_luma.value,'0.0006','Min Luma set to the black, rounded to the field step');
assert.deepEqual(els.dv_max_luma.events,['input','change'],'fields fire input/change so mirrors follow');
assert.equal(els.dvDisplayWarn.hidden,true,'no warning once they match');
assert.equal(els.dvUseDisplayBtn.disabled,true,'button disabled once they match');
assert.match(toasts.pop(),/Click Apply/,'toast tells the user to apply');
assert.equal(A.pgDvLumaIsFactory(),false,'no longer factory');

// a user value is kept and only warned about (standard transport: no clipping note)
els.dv_max_luma.value='4000';els.dv_transport.value='standard';
A.pgRenderDvDisplayInfo();
assert.equal(A.pgDvLumaIsFactory(),false,'4000 is a deliberate value');
assert.equal(els.dvDisplayWarn.children.length,1,'one warning');
assert.doesNotMatch(els.dvDisplayWarn.children[0].textContent,/clipped/,'standard DV: tone mapping, not clipping');

// transport the display does not declare
c.caps={dv_vsvdb:{...c2,low_latency:0,interface:'Standard',max_nits:4000}};
els.dv_transport.value='lldv';
A.pgRenderDvDisplayInfo();
assert.match(els.dvDisplayWarn.children[0].textContent,/declares no Low Latency Dolby Vision/,'LLDV not declared');
c.caps={dv_vsvdb:{...c2,standard:0,interface:'Low-Latency',max_nits:4000}};
els.dv_transport.value='standard';
A.pgRenderDvDisplayInfo();
assert.match(els.dvDisplayWarn.children[0].textContent,/Low Latency Dolby Vision only/,'standard not declared');

// picking Dolby Vision: the signal_mode handler swaps only factory values
const handler=app.match(/document\.getElementById\('signal_mode'\)\.addEventListener\('change',function\(\)\{[^]*?\n\}\);/)[0];
assert.match(handler,/let lumaFromDisplay=false;/,'handler tracks the swap');
assert.match(handler,/meterSyncHdrMetadataFieldMirrors\(\);\s*const display=pgDvDisplayBlock\(\);\s*if\(display&&pgDvLumaIsFactory\(\)\)\{ pgDvSetDisplayValues\(display\); lumaFromDisplay=true; \}/,
 'HDR10 values are mirrored first, then factory values replaced');
assert.match(handler,/if\(lumaFromDisplay\) toast\(/,'the swap is announced');
assert.match(app,/async function loadCapabilities\(quiet\)\{\n caps=await fetchJSON\('\/api\/capabilities'[^\n]*\n pgRenderDvDisplayInfo\(\);/,'rendered when capabilities load');

console.log('PASS dv edid display peak');

// The idle card preview sits behind a Preview button: closed by default, the
// image is requested only while it is open, and opening always fetches anew.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const root=path.join(__dirname,'../../usr/share/PGenerator/');
const app=fs.readFileSync(root+'webui-app.js','utf8');
const body=fs.readFileSync(root+'webui-body.html','utf8');
const grab=name=>{const code=app.match(new RegExp('function '+name+'\\([^]*?\\n\\}'))?.[0];assert.ok(code,name+' found');return code;};

// markup: closed by default
assert.match(body,/<div class="idle-card-stage" id="idleCardStage" aria-live="polite" hidden>/,'stage starts hidden');
assert.match(body,/<p class="idle-card-note" id="idleCardPreviewNote" hidden>/,'preview note starts hidden');
assert.match(body,/id="idleCardPreviewBtn" onclick="idleCardTogglePreview\(\)" aria-expanded="false" aria-controls="idleCardStage">Preview</,'Preview button present, collapsed');

const el=()=>({hidden:false,style:{},dataset:{},attrs:{},textContent:'',setAttribute(k,v){this.attrs[k]=v;},options:[]});
const els={idleCardStage:el(),idleCardPreviewNote:el(),idleCardPreviewBtn:el(),idleCardPreview:el(),idleCardStageEmpty:el(),idleCardStatus:el(),idleCardHideBtn:el()};
els.idleCardStage.hidden=true; els.idleCardPreviewNote.hidden=true; els.idleCardPreview.hidden=true;
let srcSets=0;
Object.defineProperty(els.idleCardPreview,'src',{set(){srcSets++;},get(){return '';}});
const c={JSON,Date,String,Number,Math,Array,API:'',encodeURIComponent,
 document:{getElementById:id=>els[id]||null,activeElement:null},
 idleCardStatusText:()=>'status',idleCardPlacePreview:()=>{},idleCardDuration:s=>s+' s',
 fetchJSON:async()=>null};
vm.createContext(c);
vm.runInContext('let idleCardState=null;let idleCardPreviewKey="";'
 +app.match(/let idleCardPreviewOpen=false;/)[0]+'\n'
 +'function idleCardRefresh(){}\n'+grab('idleCardRender')+'\n'+grab('idleCardTogglePreview')
 +';this.render=idleCardRender;this.toggle=idleCardTogglePreview;this.open=()=>idleCardPreviewOpen;',c);

const st={state:'waiting',enabled:true,delay_s:30,model:{headline:'SDR',rows:[],footer:'',kit:''}};
c.render(st);
assert.equal(srcSets,0,'no preview image requested while the preview is closed');
c.toggle();
assert.equal(c.open(),true,'Preview opens it');
assert.equal(els.idleCardStage.hidden,false,'stage shown');
assert.equal(els.idleCardPreviewNote.hidden,false,'note shown with it');
assert.equal(els.idleCardPreviewBtn.textContent,'Hide preview','button offers to hide');
assert.equal(els.idleCardPreviewBtn.attrs['aria-expanded'],'true','aria-expanded true');
assert.equal(srcSets,1,'opening fetches the preview image');
c.render(st);
assert.equal(srcSets,1,'unchanged card is not fetched again while open');
c.toggle();
assert.equal(els.idleCardStage.hidden,true,'Hide preview closes the stage');
assert.equal(els.idleCardPreviewNote.hidden,true,'and the note');
assert.equal(els.idleCardPreviewBtn.textContent,'Preview','button back to Preview');
assert.equal(els.idleCardPreviewBtn.attrs['aria-expanded'],'false','aria-expanded false');
c.render({...st,model:{...st.model,headline:'HDR10'}});
assert.equal(srcSets,1,'a changed card is not fetched while closed');
c.toggle(true);
assert.equal(srcSets,2,'reopening always fetches a fresh image');
console.log('PASS idle card preview toggle');

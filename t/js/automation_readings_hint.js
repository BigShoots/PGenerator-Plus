// Before/after readings stay off by default (each stage adds sweeps), so the
// editor and the finished-job view point users at the two stages (oldman #97).
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const vm=require('node:vm');
const root=path.join(__dirname,'../../usr/share/PGenerator');
const html=fs.readFileSync(path.join(root,'webui-automation.html'),'utf8');
const source=fs.readFileSync(path.join(root,'webui-automation.js'),'utf8');
const elements=new Map();
const element=id=>{if(!elements.has(id))elements.set(id,{style:{},dataset:{},checked:false,innerHTML:''});return elements.get(id);};
const c=vm.createContext({document:{getElementById:element,querySelectorAll:()=>[]},setTimeout(){},Date,console});
vm.runInContext(source,c);

// Editor: the hint sits under the stage checkboxes and names their labels.
const hint=html.match(/<p id="pgAutomationReadingsHint"[^>]*>([^<]*)<\/p>/);
assert.ok(hint,'editor has a readings hint element');
assert.match(hint[0],/class="auto-muted"/,'hint reuses the existing muted style');
assert.match(html,/id="pgAutomationPre"[^>]*>Before Readings</,'Before Readings label');
assert.match(html,/id="pgAutomationPost"[^>]*>After Readings</,'After Readings label');
assert.match(hint[1],/Before Readings and\/or After Readings/,'hint names the checkbox labels');
assert.ok(html.indexOf('pgAutomationReadingsHint')>html.indexOf('id="pgAutomationPost"'),'hint follows the stage checkboxes');
const updateEditor=source.slice(source.indexOf('function pgAutomationUpdateEditor(){'),source.indexOf('\n}\n',source.indexOf('function pgAutomationUpdateEditor(){')));
assert.ok(updateEditor.includes('pgAutomationUpdateReadingsHint();'),'editor refresh updates the hint');
const shown=(pre,post)=>{element('pgAutomationPre').checked=pre;element('pgAutomationPost').checked=post;vm.runInContext('pgAutomationUpdateReadingsHint()',c);return element('pgAutomationReadingsHint').style.display!=='none';};
assert.equal(shown(false,false),true,'hint shown when both readings stages are off');
assert.equal(shown(true,false),false,'hint hidden with Before Readings on');
assert.equal(shown(false,true),false,'hint hidden with After Readings on');
assert.equal(shown(true,true),false,'hint hidden with both on');
assert.equal(shown(false,false),true,'hint returns when both are switched off again');

// Job view: a settled job with neither stage gets a note above the graphs.
c.fixture={};
const note=(item,data,settled)=>{c.fixture={item,data,settled};return vm.runInContext('pgAutomationBeforeAfterNote(fixture.item,fixture.data,fixture.settled)',c);};
const cal={snapshots:[{phase:'calibration',key:'grey',snapshot:{readings:[{Y:100}]}}]};
const off={status:'complete',stages:{pre_readings:false,calibration:true,post_readings:false}};
assert.match(note(off,cal,true),/data-before-after-note/,'completed AutoCal-only job shows the note');
assert.match(note(off,cal,true),/Tick Before Readings and\/or After Readings on the job/,'note names the stages');
assert.match(note({status:'complete'},cal,true),/data-before-after-note/,'legacy items without stages default to readings off');
assert.equal(note(off,cal,false),'','no note while the job is still running');
assert.equal(note({...off,stages:{...off.stages,pre_readings:true}},cal,true),'','no note when Before Readings ran');
assert.equal(note({...off,stages:{...off.stages,post_readings:true}},cal,true),'','no note when After Readings ran');
assert.equal(note(off,{snapshots:[{phase:'post',key:'greyscale-21',snapshot:{readings:[{Y:101}]}}]},true),'','no note when after readings exist');
assert.ok(/\[data-job-toggles\]'\)\.innerHTML=[\s\S]*?\+pgAutomationBeforeAfterNote\(item,data,state\.settled\);/.test(source),'job view renders the note with its toggles');
console.log(JSON.stringify({ok:true,checks:'readings hint in editor and finished-job note'}));

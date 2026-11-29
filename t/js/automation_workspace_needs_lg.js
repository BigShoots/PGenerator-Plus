// The Automation workspace drives an LG TV, so it is shown only while a TV is
// connected, or while a run is live (a TV dropping off mid-run must not hide
// the job). Selecting it while unavailable lands on Output instead.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const app=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-app.js'),'utf8');
const lg=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-lg.js'),'utf8');
const grab=(src,name)=>{const code=src.match(new RegExp('function '+name+'\\([^]*?\\n\\}'))?.[0];assert.ok(code,name+' found');return code;};

function sandbox({connected,live,workspace,desktop=true}){
 const nav={hidden:false,style:{display:''},attrs:{},setAttribute(k,v){this.attrs[k]=v;}};
 const card={style:{display:''}};
 const selected=[];
 const c={
  window:{lgStatusState:{connected:!!connected,pinPending:false}},
  document:{
   querySelector:sel=>sel==='.desktop-nav-btn[data-workspace-target="automation"]'?nav:null,
   getElementById:id=>id==='automationCard'?card:null,
   body:{classList:{contains:cls=>cls==='layout-desktop'?desktop:false}}
  },
  pgDesktopWorkspace:workspace||'output',
  pgAutomationRunIsLive:()=>!!live,
  pgSelectDesktopWorkspace:w=>{selected.push(w);c.pgDesktopWorkspace=w;}
 };
 vm.createContext(c);
 vm.runInContext([grab(lg,'lgStatusHasSavedKey'),grab(lg,'lgStatusConnected'),grab(app,'pgAutomationWorkspaceAvailable'),grab(app,'pgSyncAutomationWorkspaceAvailability')].join('\n')
  +';this.sync=pgSyncAutomationWorkspaceAvailability;this.avail=pgAutomationWorkspaceAvailable;',c);
 return {c,nav,card,selected};
}

{ // no TV, no run: hidden in both places, and a desktop user on it is moved off
 const s=sandbox({connected:false,live:false,workspace:'automation'});
 assert.equal(s.c.sync(),false,'unavailable without a TV');
 assert.equal(s.nav.style.display,'none','nav entry hidden (display beats the flex rule)');
 assert.equal(s.nav.hidden,true,'nav entry carries the hidden attribute');
 assert.equal(s.nav.attrs['aria-hidden'],'true','hidden from assistive tech');
 assert.equal(s.card.style.display,'none','automation card hidden (tablet and desktop)');
 assert.deepEqual(s.selected,['output'],'desktop workspace moves to Output');
}
{ // TV connected: shown, workspace untouched
 const s=sandbox({connected:true,live:false,workspace:'automation'});
 assert.equal(s.c.sync(),true,'available with a connected TV');
 assert.equal(s.nav.style.display,'','nav entry shown');
 assert.equal(s.card.style.display,'','card shown');
 assert.deepEqual(s.selected,[],'no workspace change');
}
{ // TV dropped mid-run: the live run keeps it visible
 const s=sandbox({connected:false,live:true,workspace:'automation'});
 assert.equal(s.c.sync(),true,'a live run keeps the workspace');
 assert.deepEqual(s.selected,[],'operator stays on the running job');
}
{ // tablet layout: card hidden, no desktop workspace switch attempted
 const s=sandbox({connected:false,live:false,workspace:'output',desktop:false});
 s.c.sync();
 assert.equal(s.card.style.display,'none','tablet card hidden');
 assert.deepEqual(s.selected,[],'tablet never switches desktop workspace');
}
{ // a pending PIN pairing is not a connection
 const s=sandbox({connected:true,live:false});
 s.c.window.lgStatusState.pinPending=true;
 assert.equal(s.c.avail(),false,'PIN pairing in progress does not count as connected');
}
// the selector refuses a hidden Automation workspace
const sel=grab(app,'pgSelectDesktopWorkspace');
assert.match(sel,/workspace==='automation'&&!pgAutomationWorkspaceAvailable\(\)\) workspace='output'/,'pgSelectDesktopWorkspace guards the unavailable workspace');
// both state changes re-evaluate availability
assert.match(lg,/renderLgTopStatus\(r\);\s*lgRenderCurrentInput\(\);\s*if\(typeof pgSyncAutomationWorkspaceAvailability==='function'\) pgSyncAutomationWorkspaceAvailability\(\);/,'LG status update re-evaluates');
const auto=fs.readFileSync(path.join(__dirname,'../../usr/share/PGenerator/webui-automation.js'),'utf8');
assert.match(auto,/pgAutomationSyncLiveMark\(\);\s*if\(typeof pgSyncAutomationWorkspaceAvailability==='function'\)pgSyncAutomationWorkspaceAvailability\(\);/,'live-run poll re-evaluates');
console.log('PASS automation workspace needs LG');

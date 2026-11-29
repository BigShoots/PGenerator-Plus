// Offline checks for oldman #70: an LG calibration-permission refusal stops
// the Auto Cal reset retry loops and the reset-failed dialog shows the
// helper's hint without inviting another reset attempt.
const fs=require('fs'),path=require('path'),vm=require('vm'),assert=require('node:assert/strict');
const src=fs.readFileSync(path.resolve(__dirname,'../../usr/share/PGenerator/webui-workspace.js'),'utf8');
function extract(name){
 const start=src.indexOf('function '+name+'(');
 assert.ok(start>=0,name+' exists');
 let depth=0,i=src.indexOf('{',start);
 for(;i<src.length;i++){ if(src[i]==='{')depth++; else if(src[i]==='}'&&--depth===0) break; }
 return src.slice(start,i+1);
}
const ctx={};
vm.createContext(ctx);
vm.runInContext(extract('meterAutoCalLgCalibrationRefused')+'\n'+extract('meterAutoCalLgCalibrationRefusalError'),ctx);
const policy={status:'error',error_code:'lg-calibration-permission',permission_cause:'webos26-calibration-policy',
 message:'LG TV is paired and accepts normal commands, but CAL_START returned 401: ...',repair_hint:'Re-pairing will not help. This TV\'s webOS 26 firmware blocks third-party calibration.'};
assert.equal(ctx.meterAutoCalLgCalibrationRefused(policy),true,'policy refusal detected');
assert.equal(ctx.meterAutoCalLgCalibrationRefused({status:'error',error_code:'lg-calibration-start-rejected'}),false,'driver rejection still retries');
assert.equal(ctx.meterAutoCalLgCalibrationRefused({status:'ok',error_code:'lg-calibration-permission'}),false,'ok reply is not a refusal');
assert.equal(ctx.meterAutoCalLgCalibrationRefused(null),false,'no reply is not a refusal');
const err=ctx.meterAutoCalLgCalibrationRefusalError(policy,'fallback');
assert.equal(err.message,policy.repair_hint,'error carries the helper hint');
assert.equal(err.lgCalibrationRefusal,true);
assert.equal(err.lgPermissionCause,'webos26-calibration-policy');
for(const name of ['meterAutoCalHdrCalmanReset','meterAutoCalDvCalmanReset','meterAutoCalSdrCalmanReset','meterAutoCalReset3dLutBaseline']){
 const body=extract(name);
 assert.match(body,/if\(meterAutoCalLgCalibrationRefused\(response\)\) throw meterAutoCalLgCalibrationRefusalError\(response,lastMessage\);/,name+' stops retrying a calibration refusal');
}
assert.equal((src.match(/if\(meterAutoCalLgCalibrationRefused\((?:response|pictureModeReset)\)\) throw meterAutoCalLgCalibrationRefusalError/g)||[]).length,6,'all six reset retry loops stop on a calibration refusal');
assert.match(src,/current_name:'Reset failed',message:\(e&&e\.lgCalibrationRefusal\)\?resetErrorMessage:resetErrorMessage\+'\. Check the TV connection, then click Reset to try again\.'/,'reset-failed dialog does not invite a retry for a calibration refusal');
console.log('ok lg_calibration_refusal');

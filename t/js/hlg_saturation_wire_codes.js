// Page-side HLG saturation sweep codes, for t/hlg_saturation_wire_codes.t.
// Usage: node hlg_saturation_wire_codes.js <input.json>
// input: {gamuts:{key:{xyzToRgb,rgbToXyz}}, analysis:'bt709', level:75, min:0, span:1023}
// Prints {"Red 25%":[r,g,b],...} as built by meterBuildSaturationStepRgb.
const fs=require('fs'),path=require('path'),vm=require('vm');
const root=path.join(__dirname,'../../usr/share/PGenerator');
const app=fs.readFileSync(path.join(root,'webui-app.js'),'utf8');
const math=fs.readFileSync(path.join(root,'webui-colour-math.js'),'utf8');
const input=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
const G=input.gamuts;
const context={
 Math,Number,Array,Object,JSON,
 GAMUT_PRESETS:G,
 document:{getElementById:()=>null},
 meterChartIsHlg:()=>true,
 meterChartIsPq:()=>false,
 meterChartIsDv:()=>false,
 meterChartIsHdr:()=>true,
 meterDvMapModeValue:()=>'2',
 meterContainerGamut:()=>G.bt2020,
 meterAnalysisGamut:()=>G[input.analysis],
 meterStimulusSolveGamut:()=>G[input.analysis],
 meterTargetWhitePoint:()=>({x:0.3127,y:0.329}),
 meterColorLevelPercent:()=>input.level,
 // Same quantisation as the server: the level goes out as a whole code.
 meterActualSignalPercent:p=>Math.round(input.min+p/100*input.span-input.min)/input.span*100,
 meterChromaPatchRangeMin:()=>input.min,
 meterChromaPatchRangeSpan:()=>input.span,
 meterGreyTargetGammaSelection:()=>input.target_gamma||'bt1886'
};
vm.createContext(context);
vm.runInContext(math,context);
const names=['hlgOetf','hlgInverseOetf','meterTargetLinearToSignal','meterEncodeSaturationLinear',
 'meterSaturationStimulusEncodeLevel','meterSaturationSolveGamut','meterSaturationAxisGamut',
 'meterGamutColorEndpointRgb','meterGamutColorEndpointXY','meterBuildSaturationStimulusLinearRgb',
 'meterBuildSaturationStepRgb','xyzToLinRgb','linRgbToXyz'];
for(const name of names){
 const code=app.match(new RegExp('^function '+name+'\\([^]*?\\n\\}','m'))?.[0];
 if(!code) throw new Error(name+' not found in webui-app.js');
 vm.runInContext(code,context);
}
const out={};
for(const color of ['Red','Green','Blue','Cyan','Magenta','Yellow']){
 for(const sat of [25,50,75,100]) out[color+' '+sat+'%']=context.meterBuildSaturationStepRgb(color,sat);
}
process.stdout.write(JSON.stringify(out));

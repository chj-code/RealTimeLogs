"""Headless interaction checks. All MCP requests are mocked; no build or upload."""
import html
import re
import subprocess
import tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
source=(ROOT/'assets/packaging/index.html').read_text()
checks=r'''
(async()=>{try{
 const check=(v,m)=>{if(!v)throw Error(m)},settle=()=>new Promise(r=>setTimeout(r,20));
 const ide={rows:[
   {action:'androidRelease',configuration:'Release',channel:'release',environment:'prod',entry:false,firebase:'biqu-410ee'},
   {action:'androidDebug',configuration:'Debug',channel:'debug',environment:'dev-local',entry:true,firebase:'test-c5f00'},
   {action:'archive',configuration:'Release',channel:'release',environment:'prod',entry:false,firebase:'biqu-410ee'},
   {action:'run',configuration:'Debug',channel:'debug',environment:'dev-local',entry:true,firebase:'test-c5f00'}]};
 const calls=[],alerts=[],toasts=[];window.alert=m=>alerts.push(m);window.confirm=()=>true;
 window.flutter_inappwebview={callHandler:async(name,r)=>{if(name==='facToast'){toasts.push(r);return true}calls.push(r);if(r.action==='refresh'){const wasBusy=state.busy;state={...state,revision:(state.revision||0)+0.0005,busy:true};window.translationHost(state);setTimeout(()=>{state={...state,revision:(state.revision||0)+0.0005,busy:wasBusy};window.translationHost(state)},30);return {}}if(r.action==='inspectIde')return {ide};if(r.action==='changes')return {changes:{files:['lib/a.dart'],diff:'+ real business change',next_file_offset:1}};return {}}};
 let state={revision:0,ready:false,busy:true,mac:true,root:null,status:{},draft:{},job:{},log:''};
 window.translationHost(state);check(document.querySelector('#inspectIde').disabled,'inspection locked offline');check(document.querySelector('#build').disabled,'initialization locks build');check(!calls.length,'opening page never builds');
 const themeStyle=document.createElement('style');themeStyle.textContent='*{transition:none!important}';document.head.append(themeStyle);
 for(const mode of ['light','dark']){
   window.__facSetTheme(mode);
   for(const accent of ['#14b8a6','#ec4899']){
     window.__facSetAccent(accent);
     check(getComputedStyle(document.body).getPropertyValue('--accent').trim()===accent,'packaging global accent '+mode);
     const probe=document.createElement('span');probe.style.color=accent;document.body.append(probe);
     const input=document.createElement('input');input.type='checkbox';document.body.append(input);
     check(getComputedStyle(input).accentColor===getComputedStyle(probe).color,'packaging checkbox accent '+mode);
     document.body.dataset.channel='env';
     check(getComputedStyle(document.body).getPropertyValue('--channel').trim()===accent,'internal channel follows accent '+mode);
     document.body.dataset.channel='release';
     check(getComputedStyle(document.body).getPropertyValue('--channel').trim()!==accent,'release keeps semantic color '+mode);
     probe.remove();input.remove();
   }
 }
 document.body.dataset.channel='env';window.__facSetTheme('light');window.__facSetAccent('#2f7cf6');themeStyle.remove();

 state={...state,revision:1,ready:true,busy:false,root:'/project with spaces',status:{branch:'dev',recent_jobs:['abc']},projectAppInfo:{version:'1.2.0',buildNumber:'10'},appInfo:{version:'9.9.9',buildNumber:'99'},buildJob:{app_info:{version:'8.8.8',buildNumber:'88'}},draft:{channel:'env',environment:'prod',notes:'1. 修复连接',artifact:'all'}};
 window.translationHost(state);
 check(document.querySelector('#notes').value==='1. 修复连接','draft restored after async initialization');
 check(document.querySelector('#channel').value==='env','channel restored');
 check(document.querySelector('#branchName').textContent==='dev','branch name from status');
 check(document.querySelector('.branch-ver')?.textContent==='1.2.0+10','toolbar version follows projectAppInfo');
 state={...state,revision:1.1,status:{branch:'release/1.3',recent_jobs:['abc']},projectAppInfo:{version:'1.3.0',buildNumber:'27'}};
 window.translationHost(state);
 check(document.querySelector('#branchName').textContent==='release/1.3'&&document.querySelector('.branch-ver')?.textContent==='1.3.0+27','branch switch updates name and project version');
 document.querySelector('#preview').click();await settle();
 let build=calls.find(c=>c.action==='build');check(build.arguments.dry_run===true,'preview dry run');check(build.arguments.internal===true&&build.arguments.environment==='prod','env default');check(build.arguments.artifact==='all'&&!build.arguments.include_aab,'dual platform default');check(build.arguments.ios_export_method==='development','internal ios development');check(!build.arguments.upload,'upload not implicit');check(!('notes' in build.arguments)&&!('email' in build.arguments),'build-only omits upload arguments but retains draft notes');
 check(document.querySelector('#previewDialog').open,'preview opens dialog');
 state={...state,revision:1.5,busy:false,flow:null,previewLog:'flutter build apk --preview',log:'',showBuildLog:false};window.translationHost(state);
 check(document.querySelector('#previewBody').textContent.includes('flutter build apk --preview'),'preview text in dialog');
 check(!document.querySelector('#log').textContent.includes('flutter build apk --preview'),'preview not written into task log');
 document.querySelector('#closePreview').click();
 document.querySelector('#environment').value='dev_expo';document.querySelector('#environment').dispatchEvent(new Event('input'));document.querySelector('#preview').click();await settle();check(calls.filter(c=>c.action==='build').at(-1).arguments.environment==='dev_expo','selected startup environment sent');
 document.querySelector('#channel').value='release';document.querySelector('#channel').dispatchEvent(new Event('input'));check(document.querySelector('#environment').disabled&&document.querySelector('#environment').value==='prod','release visible fixed prod');check(!document.querySelector('#environmentField').classList.contains('hidden'),'startup environment always visible');
 document.querySelector('#channel').value='beta';document.querySelector('#channel').dispatchEvent(new Event('input'));check(!document.querySelector('#environment').disabled&&document.querySelector('#environment').value==='preprod','beta defaults to preprod');document.querySelector('#preview').click();await settle();check(calls.filter(c=>c.action==='build').at(-1).arguments.beta&&calls.filter(c=>c.action==='build').at(-1).arguments.environment==='preprod','beta sends preprod');
 const entry=document.querySelector('#debugEntry');
 check(!entry.checked&&!entry.disabled&&args().debug_entry===false,'beta preprod defaults off');
 check($('entryState').textContent==='已关闭'&&entry.offsetWidth>=20,'visible off state');
 check($('inspectIde').closest('.toolbarProjectOps')&&$('inspectIde').textContent.trim()==='IDE 直接打包预览','IDE preview in project toolbar');
 const beforeIde=JSON.stringify(args());
 $('inspectIde').click();await settle();
 check($('ideIntro').textContent.includes('脚本和控制台打包以各自的构建参数为准'),'IDE-only scope');
 check($('ideDialog').open&&$('ideResults').querySelectorAll('.ide-row:not(.ide-header)').length===4,'four IDE scenarios');
 check($('ideResults').textContent.includes('Archive')&&$('ideResults').textContent.includes('prod')&&!$('ideResults').textContent.includes('preprod'),'independent from console draft');
 ide.rows[2]={action:'archive',error:'配置缺失'};
 $('repeatIde').click();await settle();
 check($('ideResults').textContent.includes('配置缺失')&&$('ideResults').textContent.includes('biqu-410ee'),'isolated errors');
 $('finishIde').click();
 check(!$('ideDialog').open&&JSON.stringify(args())===beforeIde,'read-only inspection');

 entry.click();await settle();check(args(true).debug_entry&&args().debug_entry&&$('entryState').textContent==='已开启','manual override preview and build');
 document.querySelector('#artifact').dispatchEvent(new Event('input'));check(entry.checked,'unrelated change preserves override');
 const optedIn=draft();
 draftLoaded=false;window.translationHost({...state,draft:{...optedIn,betaEntryOptIn:undefined}});
 check(!args().debug_entry,'legacy preprod default is not an opt-in');
 draftLoaded=false;window.translationHost({...state,draft:optedIn});
 check(args().debug_entry,'new explicit opt-in survives reload');
 const availableEnvs=()=>[...document.querySelectorAll('#environmentChips [data-env]')].filter(b=>b.getClientRects().length).map(b=>b.dataset.env).join(',');
 check(availableEnvs()==='prod,preprod','beta shows only prod and preprod');
 for(const bad of ['dev-local','dev_expo']){
   const b=document.querySelector('[data-env="'+bad+'"]');
   check(b.disabled,'beta button disabled '+bad);
   document.querySelector('#environment').value=bad;formRules();
   check(args().environment==='preprod'&&!entry.checked,'invalid cached beta resets to preprod');
 }
 for(const [env,on] of [['prod',false],['preprod',false]]){
   document.querySelector('[data-env="'+env+'"]').click();check(entry.checked===on&&args().debug_entry===on,'entry follows '+env);
 }
 document.querySelector('[data-channel="release"]').click();check(!entry.checked&&entry.disabled&&!args().debug_entry,'release locked off');
 check(availableEnvs()==='prod'&&document.querySelector('[data-env="prod"]').disabled&&!('environment' in args()),'release prod only');
 document.querySelector('[data-channel="debug"]').click();check(entry.checked&&entry.disabled&&args().debug_entry,'debug locked on');
 document.querySelector('#channel').value='env';document.querySelector('#channel').dispatchEvent(new Event('input'));check(document.querySelector('#environment').value==='dev_expo'&&availableEnvs()==='prod,preprod,dev-local,dev_expo','internal environment restored');
 state={...state,revision:2,confirmation:{warnings:['未提交代码'],confirmation_token:'secret'}};window.translationHost(state);
 check(document.querySelector('#confirm').open,'Git confirmation visible');check(!calls.some(c=>c.action==='confirmBuild'),'no automatic Git approval');
 document.querySelector('#approve').click();await settle();check(calls.some(c=>c.action==='confirmBuild'),'explicit approval action');
 state={...state,revision:3,confirmation:null,running:true,job:{job_id:'abc',state:'running',progress:{message:'构建 APK'},started_at:(Date.now()/1000)-65},log:'<img src=x onerror=alert(1)>中文'};window.translationHost(state);
 check(!document.querySelector('#log img'),'log text is not HTML');check(document.querySelector('#notes').value==='1. 修复连接','polling preserves edits');check(document.querySelector('#build').disabled&&$('inspectIde').disabled,'no concurrent build or inspection');check(!document.querySelector('#cancel').disabled,'cancel active task');
 check(document.querySelector('#elapsed').textContent.includes('1分'),'elapsed badge uses wall clock while running');
 check(document.querySelector('#timing').textContent.includes('1分'),'timing duration live while running');
 S.job.started_at=(Date.now()/1000)-125;refreshElapsed();
 check(document.querySelector('#elapsed').textContent.includes('2分')&&document.querySelector('#timing').textContent.includes('2分'),'elapsed keeps ticking without host push');
 state={...state,revision:3.2,running:true,job:{job_id:'abc',state:'querying'}};window.translationHost(state);refreshElapsed();
 check(/\d+分/.test(document.querySelector('#elapsed').textContent),'local start clock while querying without started_at');
 document.querySelector('#cancel').click();await settle();check(calls.some(c=>c.action==='cancel'),'explicit cancellation');
 state={...state,revision:3.5,running:true,draft:{...state.draft,artifact:'all'},log:'执行命令：flutter build apk\nRunning Gradle task',job:{job_id:'abc',state:'running',artifact:'all',started_at:(Date.now()/1000)-90,progress:{message:'构建中'},artifacts:[{path:'/project/build_iot/app.ipa',label:'app.ipa'}]},buildJob:{job_id:'abc',artifact:'all',artifacts:[{path:'/project/build_iot/app.ipa',label:'app.ipa'}]}};window.translationHost(state);
 const progressRows=[...document.querySelectorAll('#packageProgress .package-progress-row')];
 check(progressRows.length===2,'dual-pack progress lists ipa and apk slots');
 check(progressRows[0].dataset.state==='ready'&&progressRows[0].textContent.includes('已产出'),'finished ipa listed as ready');
 check(progressRows[1].dataset.state==='building'&&progressRows[1].textContent.includes('构建中'),'apk slot shows building from log');
 state={...state,revision:3.6,log:'执行命令：flutter build ipa\n✓ Built IPA to build/ios/ipa'};window.translationHost(state);
 const afterIos=[...document.querySelectorAll('#packageProgress .package-progress-row')];
 check(afterIos[0].dataset.state==='ready'&&afterIos[1].dataset.state==='building'&&!afterIos[1].textContent.includes('排队'),'next slot is preparing, not queued, after iOS finished');
 const realLogIpaDone='本轮统一归档目录：/project/build_iot\n执行命令：flutter build ipa --release\n✓ Built IPA to build/ios/ipa (27.2MB)\nIPA 导出核对：已读取本次产物内的主应用描述文件\n产物：/project/build_iot/packages/BIQU Hub-env-dev-local-development.ipa.partial\n构建成功。统一归档目录：/project/build_iot；日志：/project/build_iot/logs/ipa；符号：/project/build_iot/symbols/ipa\n';
 state={...state,revision:3.7,running:true,log:realLogIpaDone,job:{job_id:'real1',state:'running',artifact:'all',started_at:(Date.now()/1000)-90},buildJob:{job_id:'real1',artifact:'all'}};window.translationHost(state);
 const liveRows1=[...document.querySelectorAll('#packageProgress .package-progress-row')];
 check(liveRows1[0].dataset.state==='ready'&&liveRows1[0].textContent.includes('BIQU Hub-env-dev-local-development.ipa')&&!liveRows1[0].textContent.includes('.partial')&&liveRows1[0].textContent.includes('已产出'),'real iot build marks ipa ready before artifacts manifest exists');
 check(liveRows1[1].dataset.state==='building'&&liveRows1[1].textContent.includes('准备构建')&&!liveRows1[1].textContent.includes('待前一个包完成'),'apk shows preparing right after ipa finishes');
 state={...state,revision:3.8,log:realLogIpaDone+'执行命令：flutter build apk --release\nRunning Gradle task \'assembleRelease\'...\n'};window.translationHost(state);
 const liveRows2=[...document.querySelectorAll('#packageProgress .package-progress-row')];
 check(liveRows2[0].dataset.state==='ready'&&liveRows2[0].textContent.includes('已产出')&&!liveRows2[0].textContent.includes('待前一个包完成'),'ipa stays ready while apk is building without artifacts array');
 check(liveRows2[1].dataset.state==='building'&&liveRows2[1].textContent.includes('构建中'),'apk shows building while gradle runs');
 state={...state,revision:4,running:false,job:{job_id:'abc',state:'partial',started_at:1700000000,finished_at:1700000120,environment:'prod',artifacts:[{path:'/project/build_iot/app.apk',sha256:'hash'}],platform_results:[{platform:'ipa',complete:false},{platform:'apk',complete:true}],uploads:[{status:'uncertain',page:'https://example.test/install'}]},buildJob:{job_id:'abc',environment:'prod',artifacts:[{path:'/project/build_iot/app.apk',sha256:'hash'}]}};window.translationHost(state);
 check(document.querySelector('#state').textContent==='部分完成','partial not success');check(document.querySelector('#progressCard').dataset.tone==='warn','partial tone');check(document.querySelector('#resultDialog').open,'finished job opens result dialog');
 check(document.querySelector('#resultTitle').textContent==='本次打包结果 · 部分完成','finished build titles as this build result: '+document.querySelector('#resultTitle').textContent);
 check(document.querySelector('#resultMeta').classList.contains('meta-grid'),'result meta uses two-column grid');
 check(document.querySelector('#resultReceipts').textContent.includes('不要直接重复上传'),'uncertain upload warning');
 [...document.querySelectorAll('#resultArtifacts button')].find(b=>b.textContent==='上传此包').click();await settle();check(!document.querySelector('#upload').checked,'manual upload independent of auto-upload');check(document.querySelector('#uploadConfirm').open,'upload confirmation');check(document.querySelector('#uploadMeta').textContent.includes('app.apk')&&document.querySelector('#uploadNotesPreview').textContent.includes('1. 修复连接'),'upload preview shows package and notes');check(!calls.some(c=>c.action==='upload'),'upload only after approval');document.querySelector('#approveUpload').click();await settle();check(calls.some(c=>c.action==='upload'&&c.notes==='1. 修复连接'),'upload explicit notes');
 document.querySelector('#channel').value='release';document.querySelector('#artifact').value='apk';document.querySelector('#upload').checked=true;document.querySelector('#notes').value='';document.querySelector('#build').click();await settle();check(!alerts.length&&toasts.includes('请先填写本次更新说明'),'missing notes blocked');
 document.querySelector('#notes').value='1. 业务改动';document.querySelector('#changes').click();await settle();check(document.querySelector('#diff').textContent.includes('+ real business change'),'actual diff visible');document.querySelector('#nextDiff').click();await settle();check(calls.some(c=>c.action==='changes'&&c.arguments.file_offset===1),'change pagination');document.querySelector('#closeDiff').click();

 document.querySelector('#channel').value='env';document.querySelector('#channel').dispatchEvent(new Event('input'));document.querySelector('#artifact').value='ipa';document.querySelector('#upload').checked=false;document.querySelector('#exportOptionsPlist').value='/tmp/ExportOptions.plist';document.querySelector('#exportOptionsPlist').dispatchEvent(new Event('input'));document.querySelector('#preview').click();await settle();
 const plistBuild=calls.filter(c=>c.action==='build').at(-1).arguments;check(plistBuild.export_options_plist==='/tmp/ExportOptions.plist'&&!('ios_export_method' in plistBuild),'plist exclusive with ios method');check(document.querySelector('#iosMethod').disabled,'plist visibly overrides method');
 document.querySelector('[data-channel="beta"]').click();
 check(!args().export_options_plist,'internal plist does not leak to beta');
 document.querySelector('[data-channel="release"]').click();
 check(!args().export_options_plist,'internal plist does not leak to release');
 document.querySelector('[data-channel="env"]').click();
 check(args().export_options_plist==='/tmp/ExportOptions.plist','restore internal plist');
 state={...state,revision:5,running:false,job:{job_id:'upload1',state:'succeeded',operation:'upload'},buildJob:{job_id:'abc',environment:'dev_expo',artifacts:[{path:'/project/a.ipa'},{path:'/project/b.apk'}]},receipts:[{path:'/project/a.ipa',status:'uploaded'}]};window.translationHost(state);
 document.querySelector('#openResult').click();check(document.querySelector('#resultDialog').open,'session result opens dialog');
 check(document.querySelectorAll('#resultArtifacts .artifact').length===2,'upload retains both build artifacts');check(document.querySelector('#resultArtifacts').textContent.includes('已上传'),'receipt bound to artifact');
 check(document.querySelector('#uploadAll')&&document.querySelector('#uploadAll').textContent.includes('两个包'),'bulk upload button for dual artifacts');
 document.querySelector('#uploadAll').click();await settle();
 check(document.querySelector('#uploadConfirm').open&&document.querySelector('#uploadMeta').textContent.includes('2 个包'),'bulk confirm lists both packages');
 check(document.querySelector('#uploadNotesPreview').textContent.length>0,'bulk confirm shows notes');
 const beforeBulk=calls.filter(c=>c.action==='upload').length;
 document.querySelector('#approveUpload').click();await settle();
 const bulkUploads=calls.filter(c=>c.action==='upload').slice(beforeBulk);
 check(bulkUploads.length===2&&bulkUploads[0].index===0&&bulkUploads[1].index===1,'bulk upload sends both indexes in order');
 check(!document.querySelector('#uploadConfirm').open,'bulk upload closes confirm');
 document.querySelector('#openResult').click();
 [...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[1].click();await settle();check(document.querySelector('#uploadMeta').textContent.includes('b.apk')&&document.querySelector('#uploadMeta').textContent.includes('dev_expo')&&document.querySelector('#uploadNotesPreview').textContent.length>0,'next platform upload confirm preview');document.querySelector('#declineUpload').click();document.querySelector('#closeResult').click();
 check(!document.querySelector('#viewLastResult'),'no always-on last-result button');
 state={...state,revision:6,job:{job_id:'missing',state:'unavailable'},error:'任务不存在'};window.translationHost(state);check(!document.querySelector('#build').disabled&&!document.querySelector('#choose').disabled,'missing history does not lock controls');check(document.querySelector('#errorText').textContent==='任务不存在','error readable');document.querySelector('#dismissError').click();await settle();check(calls.some(c=>c.action==='dismissError'),'dismiss error action');
 check(getComputedStyle(document.querySelector('.actions')).position==='fixed','build actions stay visible');check(document.querySelector('.actions').getBoundingClientRect().bottom<=innerHeight,'build action inside viewport');check(!document.querySelector('.advanced').open,'advanced collapsed by default');

 const originalHandler=window.flutter_inappwebview.callHandler;
 window.flutter_inappwebview.callHandler=async(_,r)=>{calls.push(r);if(r.action==='refresh'){state={...state,revision:7,busy:false,error:null};window.translationHost(state);return {}}if(r.action==='upload')return {error:'包已被替换，拒绝上传'};return {}};
 await operation('refresh');check([...document.querySelectorAll('#historyList button')].every(b=>!b.disabled),'history controls unlock after host push before reply');
 document.querySelector('#openResult').click();
 [...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[1].click();document.querySelector('#approveUpload').click();await settle();
 check(document.querySelector('#uploadConfirm').open,'failed upload keeps confirmation');check(document.querySelector('#uploadError').textContent.includes('包已被替换')&&!document.querySelector('#uploadError').classList.contains('hidden'),'failure visible inside modal');check(!document.querySelector('#approveUpload').disabled,'explicit retry available');
 window.flutter_inappwebview.callHandler=async()=>({});document.querySelector('#approveUpload').click();await settle();check(!document.querySelector('#uploadConfirm').open,'successful retry closes modal');window.flutter_inappwebview.callHandler=originalHandler;

 const sharedNotes='1. 修复设备连接\n2. 优化耗材查看';document.querySelector('#notes').value=sharedNotes;
 const beforeUploads=calls.filter(c=>c.action==='upload').length;
 for(const index of [0,1]){[...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[index].click();check(document.querySelector('#uploadNotesPreview').textContent.includes(sharedNotes),'confirmation shows common notes');document.querySelector('#approveUpload').click();await settle()}
 const sharedUploads=calls.filter(c=>c.action==='upload').slice(beforeUploads);check(sharedUploads.length===2&&sharedUploads.every(c=>c.notes===sharedNotes),'iOS and Android manual uploads reuse notes');check(sharedUploads[0].index===0&&sharedUploads[1].index===1,'separate platform uploads');
 document.querySelector('#artifact').value='all';document.querySelector('#upload').checked=true;document.querySelector('#preview').click();await settle();const sharedBuild=calls.filter(c=>c.action==='build').at(-1).arguments;check(sharedBuild.artifact==='all'&&sharedBuild.upload&&sharedBuild.notes===sharedNotes,'dual platform auto-upload preview still shows upload');
 document.querySelector('#notes').value=sharedNotes;document.querySelector('#upload').checked=true;const buildsBefore=calls.filter(c=>c.action==='build').length;document.querySelector('#build').click();for(let i=0;i<100&&calls.filter(c=>c.action==='build').length===buildsBefore;i++)await settle();
 const lastBuildAt=calls.findLastIndex(c=>c.action==='build');check(calls.slice(lastBuildAt-2,lastBuildAt).map(c=>c.action).join()==='refresh,saveDraft','real build refreshes project first: '+calls.slice(lastBuildAt-3,lastBuildAt+1).map(c=>c.action).join());
 const realAutoBuild=calls.filter(c=>c.action==='build').at(-1).arguments;check(realAutoBuild.upload===false,'real build defers upload to desktop confirm');check(pendingAutoUpload===true,'auto-upload armed after build click');
 state={...state,revision:7.1,running:true,historyBrowse:false,job:{job_id:'autoUp',state:'running',started_at:1700001000},buildJob:{job_id:'autoUp',environment:'prod',artifacts:[]},log:'构建中'};window.translationHost(state);
 state={...state,revision:7.2,running:false,job:{job_id:'autoUp',state:'succeeded',started_at:1700001000,finished_at:1700001120,environment:'prod',artifacts:[{path:'/project/build_iot/app.ipa',sha256:'hash2'},{path:'/project/build_iot/app.apk',sha256:'hash'}]},buildJob:{job_id:'autoUp',environment:'prod',artifacts:[{path:'/project/build_iot/app.ipa',sha256:'hash2'},{path:'/project/build_iot/app.apk',sha256:'hash'}]},log:'构建成功'};window.translationHost(state);
 check(document.querySelector('#uploadConfirm').open,'auto-upload opens preview after success');
 check(!document.querySelector('#uploadCountdownBar').classList.contains('hidden'),'countdown bar visible');
 check(document.querySelector('#uploadCountdownText').textContent.includes('自动上传'),'countdown hint shown');
 check(document.querySelector('#uploadMeta').textContent.includes('2 个包'),'auto preview lists packages');
 document.querySelector('#pauseUploadCountdown').click();
 check(document.querySelector('#uploadCountdownBar').classList.contains('paused')&&document.querySelector('#pauseUploadCountdown').textContent.includes('继续'),'countdown can pause');
 document.querySelector('#pauseUploadCountdown').click();
 check(!document.querySelector('#uploadCountdownBar').classList.contains('paused')&&document.querySelector('#pauseUploadCountdown').textContent.includes('暂停'),'countdown can resume');
 const beforeAuto=calls.filter(c=>c.action==='upload').length;
 document.querySelector('#approveUpload').click();await settle();
 check(calls.filter(c=>c.action==='upload').length-beforeAuto===2,'confirm uploads immediately without waiting');
 check(!document.querySelector('#uploadConfirm').open,'auto confirm closes dialog');
 check(pendingAutoUpload===false,'auto-upload flag cleared');
 document.querySelector('#openResult').click();
 check(document.querySelector('#resultDialog').open,'reopen result for manual upload checks');
 document.querySelector('.notes-mode [data-notes-mode="split"]').click();check(document.querySelector('#notesMode').value==='split','notes mode switches to split');check(document.querySelector('#notesShared').classList.contains('hidden')&&!document.querySelector('#notesSplit').classList.contains('hidden'),'split shows dual textareas');check(document.querySelector('#notesIos').value===sharedNotes&&document.querySelector('#notesAndroid').value===sharedNotes,'split seeds both sides from shared');
 document.querySelector('#notesIos').value='iOS 专属说明';document.querySelector('#notesAndroid').value='Android 专属说明';
 const beforeSplit=calls.filter(c=>c.action==='upload').length;
 [...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[0].click();check(document.querySelector('#uploadNotesPreview').textContent.includes('iOS 专属说明'),'split confirm uses iOS notes');document.querySelector('#approveUpload').click();await settle();
 [...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[1].click();check(document.querySelector('#uploadNotesPreview').textContent.includes('Android 专属说明'),'split confirm uses Android notes');document.querySelector('#approveUpload').click();await settle();
 const splitUploads=calls.filter(c=>c.action==='upload').slice(beforeSplit);check(splitUploads[0].notes==='iOS 专属说明'&&splitUploads[1].notes==='Android 专属说明','split uploads per platform');
 toasts.length=0;document.querySelector('#artifact').value='all';document.querySelector('#upload').checked=true;document.querySelector('#preview').click();await settle();check(!alerts.length&&toasts.some(m=>m.includes('独立模式下暂不支持双端自动上传')),'split blocks dual auto-upload');
 document.querySelector('.notes-mode [data-notes-mode="shared"]').click();check(document.querySelector('#notesMode').value==='shared'&&!document.querySelector('#notesShared').classList.contains('hidden'),'back to shared mode');
 check(!document.querySelector('#changesPlatform'),'notes card no longer has platform selector');
 if(document.querySelector('#resultDialog').open)document.querySelector('#closeResult').click();
 if(document.querySelector('#previewDialog').open)document.querySelector('#closePreview').click();
 const notes=document.querySelector('#notes');notes.value='中文ABC';notes.focus();notes.setSelectionRange(2,5);check(window.__facEdit('copy')==='ABC','Windows copy selected text');window.__facEdit('paste','更新');check(notes.value==='中文更新','Windows paste preserves surrounding text');window.__facEdit('selectAll');check(window.__facEdit('cut')==='中文更新'&&notes.value==='','Windows select all and cut');notes.value='只读';notes.readOnly=true;notes.setSelectionRange(0,2);window.__facEdit('paste','覆盖');check(notes.value==='只读','readonly protected');notes.readOnly=false;
 const scrollBox=document.createElement('div');scrollBox.style.cssText='position:fixed;left:0;top:0;width:100px;height:100px;overflow:auto;z-index:100';scrollBox.innerHTML='<div style="height:1000px">scroll</div>';document.body.append(scrollBox);window.__facWheel(20,20,0,100);await new Promise(r=>setTimeout(r,80));check(scrollBox.scrollTop>0,'Windows nested wheel fallback');scrollBox.scrollTop=0;scrollBox.dispatchEvent(new WheelEvent('wheel',{bubbles:true}));window.__facWheel(20,20,0,100);await new Promise(r=>setTimeout(r,80));check(scrollBox.scrollTop===0,'native wheel suppresses duplicate fallback');scrollBox.remove();

 document.querySelector('#channel').value='debug';document.querySelector('#channel').dispatchEvent(new Event('input'));check(document.querySelector('#artifact').value==='apk','Debug locks APK');check([...document.querySelector('#artifact').options].filter(o=>o.value!=='apk').every(o=>o.disabled),'Debug excludes other artifacts');check(document.querySelector('#obfuscate').disabled&&document.querySelector('#obfuscate').value==='no','Debug disables obfuscation');document.querySelector('#environment').value='preprod';document.querySelector('#environment').dispatchEvent(new Event('input'));document.querySelector('#notes').value='UI 验收';document.querySelector('#preview').click();await settle();let debugArgs=calls.filter(c=>c.action==='build').at(-1).arguments;check(debugArgs.debug&&debugArgs.internal&&debugArgs.artifact==='apk'&&debugArgs.environment==='preprod'&&!debugArgs.obfuscate,'Debug parameters');check(!('export_options_plist' in debugArgs)&&!('ios_export_method' in debugArgs),'Debug omits iOS parameters');document.querySelector('#changes').click();await settle();check(calls.filter(c=>c.action==='changes').at(-1).arguments.debug===true,'Debug history is isolated');document.querySelector('#closeDiff').click();
 document.querySelector('#channel').value='env';document.querySelector('#channel').dispatchEvent(new Event('input'));check(!document.querySelector('#obfuscate').disabled,'leaving Debug unlocks options');check(![...document.querySelector('#artifact').options].find(o=>o.value==='all').disabled,'Release dual platform remains available');
 check(document.querySelector('#configPane')&&document.querySelector('#midPane')&&document.querySelector('#logPane'),'three panes present');
 check(document.querySelector('#dividerLeft')&&document.querySelector('#dividerRight'),'dual dividers');
 check(document.querySelector('#midPane').contains(document.querySelector('#historyList'))&&document.querySelector('#midPane').contains(document.querySelector('#notes')),'notes and history live in mid pane');
 check(document.querySelector('#logPane').contains(document.querySelector('#log'))&&document.querySelector('#logPane').contains(document.querySelector('#progressCard')),'progress and log live in right pane');
 check(!document.querySelector('#historyDialog')&&!document.querySelector('#mainPane'),'legacy history dialog and main pane removed');
 document.querySelector('#openHistory').click();check(document.querySelector('#historyCard').classList.contains('accent'),'history shortcut highlights mid pane card');
 const midW=document.querySelector('#midPane').getBoundingClientRect().width;
 const logW=document.querySelector('#logPane').getBoundingClientRect().width;
 check(Math.abs(midW-logW)<48,'mid and log share remaining width evenly by default');

 document.querySelector('.notes-mode [data-notes-mode="shared"]').click();
 document.querySelector('#notes').value='归档说明文案';
 state={...state,revision:9,running:false,historyBrowse:false,busy:false,log:'构建与上传完成',job:{job_id:'done1',state:'succeeded',environment:'prod'},buildJob:{job_id:'done1',environment:'prod',artifacts:[{path:'/project/final.ipa',label:'final.ipa'},{path:'/project/final.apk',label:'final.apk'}]},receipts:[{path:'/project/final.ipa',status:'uploaded',page:'https://example.test/ios'},{path:'/project/final.apk',status:'uploaded',page:'https://example.test/android'}],lastResult:null};
 window.translationHost(state);
 check(document.querySelector('#sessionResultTitle').textContent.includes('本次'),'current session still labeled 本次');
 document.querySelector('#openResult').click();
 window.flutter_inappwebview.callHandler=async(_,r)=>{
   calls.push(r);
   if(r.action==='prepareNextBuild'){
     const archived={buildJob:state.buildJob,job:state.job,receipts:state.receipts,notes:r.notes,appInfo:{version:'1.2.0',buildNumber:'10'}};
     state={...state,revision:9.1,buildJob:{},job:{},receipts:[],log:'',draft:{...(state.draft||{}),notes:'',notesIos:'',notesAndroid:''},lastResult:archived};
     window.translationHost(state);
     return {lastResult:archived};
   }
   if(r.action==='upload')return {ok:true,receipts:state.receipts};
   return {};
 };
 [...document.querySelectorAll('#resultArtifacts button')].filter(b=>b.textContent==='上传此包')[0].click();
 document.querySelector('#approveUpload').click();await settle();
 check(calls.some(c=>c.action==='prepareNextBuild'&&c.notes?.shared==='归档说明文案'),'archives notes then prepares next build');
 check(document.querySelector('#notes').value==='','clears update notes after upload archive');
 check(document.querySelector('#log').textContent==='','clears task log after upload archive');
 check(document.querySelector('#sessionResultTitle').textContent.includes('上次')&&document.querySelector('#openResult').textContent.includes('查看上次'),'session card switches to last result');
 if(document.querySelector('#resultDialog').open)document.querySelector('#closeResult').click();
 document.querySelector('#openResult').click();
 check(document.querySelector('#resultTitle').textContent.includes('上次'),'view last result title');
 check(document.querySelector('#resultNotesBody')?.textContent.includes('归档说明文案'),'last result shows archived notes');
 check(![...document.querySelectorAll('#resultArtifacts button')].some(b=>b.textContent==='上传此包'),'last result hides re-upload actions');
 check([...document.querySelectorAll('#resultArtifacts button')].some(b=>b.textContent==='打开安装页'),'last result can open install page');
 if(document.querySelector('#resultDialog').open)document.querySelector('#closeResult').click();
 // 已有上次归档、产物还没推过来时构建结束：弹窗仍应是本次打包结果，而不是上次 / 历史。
 state={...state,revision:11,running:true,historyBrowse:false,job:{job_id:'next1',state:'running'},buildJob:{job_id:'next1',artifacts:[]},receipts:[]};window.translationHost(state);
 state={...state,revision:12,running:false,job:{job_id:'next1',state:'succeeded'},buildJob:{job_id:'next1',artifacts:[]}};window.translationHost(state);
 check(document.querySelector('#resultDialog').open&&document.querySelector('#resultTitle').textContent==='本次打包结果 · 完成','build finish with archived last result still shows this build: '+document.querySelector('#resultTitle').textContent);
 state={...state,revision:13,buildJob:{job_id:'next1',artifacts:[{path:'/project/next.apk',label:'next.apk'}]}};window.translationHost(state);
 check(document.querySelector('#resultTitle').textContent==='本次打包结果 · 完成'&&document.querySelector('#resultArtifacts').textContent.includes('next.apk'),'late artifacts fill this build result: '+document.querySelector('#resultTitle').textContent+' | '+document.querySelector('#resultArtifacts').textContent.slice(0,200));

 // build_iot 内容管理：列表、筛选、快速选择、两步删除、打包中禁止删除。
 if(document.querySelector('#resultDialog').open)document.querySelector('#closeResult').click();
 const day=864e5,now=Date.now(),B='/project/build_iot';
 const pkg=(name,kind,age,extra={})=>({path:`${B}/packages/${name}`,name,category:'package',kind,size:50*1024*1024,modified:now-age*day,inUse:false,meta:{environment:'qa',channel:'internal',branch:'main',commit:'abc12345'},...extra});
 let iotItemsMock=[
   pkg('n1.ipa','ipa',0,{inUse:true,version:'1.2.0+28',meta:{environment:'prod',channel:'release',notes:'修复登录问题'}}),
   pkg('n2.ipa','ipa',2),pkg('n3.ipa','ipa',5),pkg('n4.ipa','ipa',10),pkg('n5.ipa','ipa',40),
   pkg('a1.apk','apk',1),
   {path:`${B}/packages/old.apk.json`,name:'old.apk.json',category:'orphan',kind:'apk',size:300,modified:now-3*day,inUse:false,meta:{}},
   {path:`${B}/packages/half.aab.partial`,name:'half.aab.partial',category:'partial',kind:'aab',size:900,modified:now,inUse:false,meta:{}},
   {path:`${B}/logs/ipa`,name:'logs/ipa',category:'logs',kind:'dir',files:4,size:2048,modified:now-20*day,inUse:false},
   {path:`${B}/symbols/ios`,name:'symbols/ios',category:'symbols',kind:'dir',files:2,size:45*1024*1024,modified:now-1*day,inUse:false},
 ];
 const iotScan=()=>({exists:true,root:B,items:iotItemsMock,totals:{}});
 const iotCalls=[];
 window.flutter_inappwebview.callHandler=async(_,r)=>{
   iotCalls.push(r);
   if(r.action==='iotFiles')return iotScan();
   if(r.action==='iotDelete'){const gone=new Set(r.paths);const freed=iotItemsMock.filter(i=>gone.has(i.path)).reduce((s,i)=>s+i.size,0);iotItemsMock=iotItemsMock.filter(i=>!gone.has(i.path));return {deleted:gone.size,freed,failed:[],scan:iotScan()}}
   return {};
 };
 check(!$('openIot').disabled,'build_iot manager available with project');
 $('openIot').click();await settle();await settle();
 check($('iotDialog').open&&iotCalls.some(c=>c.action==='iotFiles'),'opens and scans build_iot');
 const iotRows=()=>[...document.querySelectorAll('#iotList .iot-row')];
 check(iotRows().length===10,'lists all items: '+iotRows().length);
 check(iotRows()[0].textContent.includes('当前结果')||iotRows().some(r=>r.textContent.includes('当前结果')),'in-use package tagged');
 check(iotRows().find(r=>r.dataset.path.endsWith('n1.ipa')).textContent.includes('1.2.0+28 · prod · 正式'),'package meta line');
 const chipKeys=[...document.querySelectorAll('#iotChips [data-iot-cat]')].map(b=>b.dataset.iotCat).join(',');
 check(chipKeys==='all,ipa,apk,logs,symbols,junk','chips only for present categories: '+chipKeys);
 document.querySelector('#iotChips [data-iot-cat="ipa"]').click();
 check(iotRows().length===5&&iotRows()[0].dataset.path.endsWith('n1.ipa'),'ipa filter newest first');
 $('iotSort').value='size';$('iotSort').dispatchEvent(new Event('change'));$('iotSort').value='new';$('iotSort').dispatchEvent(new Event('change'));
 document.querySelector('[data-iot-pick="keep3"]').click();
 check([...iot.picked].sort().join()==[`${B}/packages/n4.ipa`,`${B}/packages/n5.ipa`].join(),'keep newest 3 per kind: '+[...iot.picked]);
 document.querySelector('[data-iot-pick="none"]').click();check(!iot.picked.size,'clear selection');
 document.querySelector('#iotChips [data-iot-cat="all"]').click();
 document.querySelector('[data-iot-pick="old7"]').click();
 check(iot.picked.size===3&&!iot.picked.has(`${B}/packages/n1.ipa`),'older than 7 days: '+[...iot.picked]);
 document.querySelector('[data-iot-pick="none"]').click();
 document.querySelector('[data-iot-pick="junk"]').click();check(iot.picked.size===2,'orphan and partial picks');
 $('iotSearch').value='symbols';$('iotSearch').dispatchEvent(new Event('input'));
 check(iotRows().length===1,'search filters');
 iotRows()[0].click();check(iot.picked.size===3&&iotRows()[0].classList.contains('picked'),'row click toggles selection');
 $('iotSearch').value='';$('iotSearch').dispatchEvent(new Event('input'));
 check($('iotSelInfo').textContent.includes('已选 3 项'),'footer shows selection');
 $('iotDelete').click();await settle();
 check(!iotCalls.some(c=>c.action==='iotDelete')&&$('iotDelete').textContent.startsWith('确认删除 3 项'),'bulk delete needs confirm');
 $('iotDelete').click();await settle();await settle();
 const bulk=iotCalls.find(c=>c.action==='iotDelete');
 check(bulk&&bulk.paths.length===3&&iotRows().length===7&&!iot.picked.size,'bulk delete removes and refreshes');
 check($('iotNotice').textContent.includes('已删除 3 项'),'delete report');
 const rowDel=iotRows().find(r=>r.dataset.path.endsWith('n5.ipa')).querySelector('[data-iot-del]');
 rowDel.click();await settle();check(rowDel.textContent==='确认删除','row delete arms first');
 rowDel.click();await settle();await settle();
 check(iotCalls.filter(c=>c.action==='iotDelete').at(-1).paths.join()===`${B}/packages/n5.ipa`&&iotRows().length===6,'row delete after confirm');
 iotRows().find(r=>r.dataset.path.endsWith('a1.apk')).querySelector('[data-iot-reveal]').click();await settle();
 check(iotCalls.at(-1).action==='iotReveal'&&iotCalls.at(-1).path.endsWith('a1.apk'),'reveal single item');
 iotRows()[1].click();
 state={...state,revision:14,running:true};window.translationHost(state);
 check($('iotDelete').disabled&&iotRows().every(r=>r.querySelector('[data-iot-del]').disabled),'deletion locked while building');
 state={...state,revision:15,running:false};window.translationHost(state);
 check(!$('iotDelete').disabled,'deletion unlocked after build');
 $('closeIot').click();check(!$('iotDialog').open,'close manager');

 document.body.dataset.testResult='PASS packaging UI checks';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}})();
'''
source=source.replace('</body>','<script>'+checks+'</script></body>')
with tempfile.TemporaryDirectory() as tmp:
 path=Path(tmp)/'test.html';path.write_text(source)
 result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(tmp)/'profile'),'--window-size=1440,1100','--virtual-time-budget=5000','--dump-dom',path.as_uri()],capture_output=True,text=True,timeout=45)
 match=re.search(r'data-test-result="([^"]*)"',result.stdout);report=html.unescape(match.group(1)) if match else result.stderr[-1200:];print(report)
 if result.returncode or not report.startswith('PASS'):raise SystemExit(1)

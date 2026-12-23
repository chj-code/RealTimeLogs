"""Headless WebView state checks. No serial device or real host actions."""
import html
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

page = (Path(__file__).resolve().parents[1] / "assets/device_log/index.html").read_text()
browser = os.getenv("CHROME") or shutil.which("chrome") or shutil.which("chromium")
if not browser:
    browser = (r"C:\Program Files\Google\Chrome\Application\chrome.exe" if os.name == "nt"
               else "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
checks = r"""
(async () => {
  const calls = [];
  let pageReady = 0;
  let rejectSerial = false;
  const toasts = [];
  const noData = '未收到数据，请确认设备正在持续输出日志后重试。';
  let silentPort = false;
  window.flutter_inappwebview = {callHandler:async (name,request) => {
    if(name==='facToast'){toasts.push(request);return true;}
    if(request.action==='serialPageReady'){pageReady++;return {};}
    calls.push(request);
    if(request.action==='probeBaud' && silentPort)return {error:noData};
    if(request.action==='probeBaud')return {baud:57600};
    if(request.action==='setSerialOptions' && rejectSerial)return {error:'保存失败'};
    if(request.action==='listHistory')return {items:[{name:'serial.log',port:'COM12',time:'12:23',baud:115200,size:1234}]};
    if(request.action==='readHistory')return request.offset ? {text:'第二页'} : {text:'第一行 <b>原文</b>',next:22};
    return {};}};
  const check = (v, label) => {if (!v) throw Error(label);};
  const base = {ready:true,ports:[],frames:[],series:[],totalFrames:0,filterKey:'all',levelFilter:'all',
    serialOptions:{bits:'8',parity:'N',stops:'1',flow:'none',encoding:'utf-8'},
    env:{python:{ok:true},pyserial:{ok:true},esptool:{ok:true}},autoScroll:true,baud:115200};
  const live = {...base,ports:['COM12'],port:'COM12',running:true,totalFrames:2};
  const row = seq => ({seq,raw:'连接 '+seq,text:'连接 '+seq,level:'info',tag:'test',time:'12:00:00'});
  try {
    const input=document.createElement('textarea');
    document.body.appendChild(input);input.value='串口COM1';input.focus();input.setSelectionRange(2,6);
    check(window.__facEdit('copy')==='COM1','复制串口选区');
    window.__facEdit('paste','COM2');
    check(input.value==='串口COM2','粘贴替换选区');
    window.__facEdit('selectAll');
    check(window.__facEdit('cut')==='串口COM2'&&!input.value,'全选剪切');
    input.remove();
    const unconfigured = {...base,env:{basicOk:false,python:{ok:false},pyserial:{ok:false,required:true}}};
    window.translationHost(unconfigured);
    check($('refresh').disabled && $('rescan').disabled && !$('openEnv').disabled &&
      $('loglist').textContent.includes('配置 Python 环境') && !toasts.length,'quiet unconfigured startup');
    window.translationHost({...base,env:{...base.env,basicOk:false,pyserial:{ok:false,required:true}}});
    check($('refresh').disabled && $('loglist').textContent.includes('pyserial'),'missing Windows serial library');
    window.translationHost(base);
    check(pageReady===1 && !$('refresh').disabled,'first render acknowledged once, scan recovers');
    window.translationHost({...live,totalFrames:0,noInput:true});
    check($('loglist').textContent.includes('尚未收到字节') && !$('stop').disabled && !toasts.length,'silent device stays connected');
    window.translationHost({...live,totalFrames:0,noInput:false});
    check(!$('loglist').textContent.includes('尚未收到字节'),'clear idle diagnostic on first input');
    window.translationHost(base);
    document.querySelector('[data-view=diagnosis]').click();
    check($('viewDiagnosis').offsetWidth && !$('viewFlash').offsetWidth && !$('viewLogs').offsetWidth,'diagnosis tab');
    check(!calls.some(x=>x.action==='diagnose') && $('diagnose').disabled && !$('offlineDiagnosis').disabled,'opening is passive');
    const diag = {...base,port:'COM12',ports:['COM12'],diagnosis:{size:4194304,source:'COM12',chip:'ESP32-C3',mac:'11:22:33:44:55:66',tableOk:true,bootOk:true,target:'ota_1',sha256:'f'.repeat(64),
      parts:[{name:'<img src=x>',kind:1,offset:36864,size:8192},{name:'ota_1',kind:0,offset:65536,size:1048576,target:true,valid:true,version:'1.2.3',status:'镜像有效'}],
      comparison:{matches:['ota_1'],name:'demo.bin',size:55}},logSummary:{lines:12,issues:[{title:'看门狗异常',count:3,first:'08:12',last:'08:56',advice:'检查任务'}]}};
    window.translationHost({...diag,flashBaud:921600});
    check($('readBaud')?.offsetWidth && $('readBaud').value==='460800' && !$('flashBaud').offsetWidth && !$('baud').offsetWidth,'independent diagnosis rate');
    $('readBaud').value='115200';$('readBaud').dispatchEvent(new Event('change'));
    check(calls.at(-1).action==='setReadBaud' && calls.at(-1).baud===115200 && $('diagnose').disabled,'save read rate before reading');
    await new Promise(resolve=>setTimeout(resolve,0));
    document.querySelector('[data-view=flash]').click();
    check($('flashBaud').value==='921600' && !$('readBaud').offsetWidth,'diagnosis does not change flash baud');
    document.querySelector('[data-view=diagnosis]').click();
    check($('readBaud').value==='115200' && $('baud').value==='115200','read rate retained');
    window.translationHost(diag);
    check(!$('diagnose').disabled && $('viewDiagnosis').textContent.includes('1.2.3') && !$('viewDiagnosis').querySelector('img'),'parsed metadata is escaped');
    check($('romRead') && !$('romRead').checked,'standard mode default');
    $('romRead').click();
    check(!calls.some(x=>x.action==='diagnose'),'choosing ROM mode cannot open a port');
    $('diagnose').click();
    check(calls.at(-1).action==='diagnose' && calls.at(-1).rom===true,'ROM read explicitly requested');
    window.translationHost({...diag,port:'COM8',ports:['COM8']});
    check(!$('romRead').checked,'mode resets on device change');
    window.translationHost({...diag,reference:'demo.bin'});
    check(!$('referenceName').textContent.includes('下次分析'),'existing snapshot can be compared immediately');
    check($('diagMap').children.length>=2 && $('diagIssues').textContent.includes('看门狗') && $('diagResult').textContent.includes('一致'),'map, matching and issues');
    check($('backupSelection').options.length===3 && !$('saveBackup').disabled,'full, app and partition table');
    check($('viewDiagnosis').scrollWidth<=$('viewDiagnosis').clientWidth,'diagnosis fits');
    window.translationHost({...diag,readingFlash:true,portBusy:true,readPercent:36});
    check($('readBaud').disabled && $('romRead').disabled,'rate and mode locked during read');
    check($('diagnose').disabled && !$('cancelDiagnosis').disabled && !$('cancelDiagnosis').hidden && $('readStatus').textContent.includes('36%'),'progress and cancellation');
    window.translationHost({...diag,readingFlash:true,readElapsed:450,readPercent:30,readProgressTime:450,portBusy:true});
    check($('readState').textContent.includes('07:30') && $('readState').textContent.includes('17:30'),'elapsed and remaining are based on device progress');
    window.translationHost({...diag,readingFlash:true,readElapsed:1500,readPercent:100,portBusy:true});
    check($('readStatus').textContent.includes('校验') && $('saveBackup').disabled,'100 percent read still needs verification');
    window.translationHost({...diag,readingFlash:true,readOffline:true,portBusy:true});
    check($('readStatus').textContent.includes('本地') && !$('readState').textContent.includes('剩余'),'offline analysis has no device ETA');
    window.translationHost({...diag,diagnosis:{size:4194304,warnings:['无法验证引导程序'],parts:[],tableOk:false}});
    check($('backupSelection').options.length===1 && $('diagResult').textContent.includes('无法验证引导程序'),'invalid table only allows full backup');
    window.translationHost(base);
    window.translationHost({...base,waitingReconnect:true,status:'error',statusText:'等待重连'});
    check($('status').textContent.includes('等待重连') && !$('stop').disabled && $('stop').textContent.includes('取消'),'cancel pending reconnect');
    window.translationHost(base);
    $('journalButton').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check($('journalDialog').open && calls.at(-1).action==='readJournal','journal independent of ports');
    $('journalDialog').querySelector('.closeDialog').click();
    check(!$('journalDialog').open,'close journal');
    document.querySelector('[data-view=logs]').click();
    calls.length=0;
    window.translationHost({...base,dark:true});
    for(const view of ['logs','flash','logs']){
      const tab=document.querySelector('[data-view='+view+']');
      tab.click();
      tab.getAnimations().forEach(animation=>animation.finish());
      check(getComputedStyle(tab).color==='rgb(255, 255, 255)','white selected text in dark mode '+view);
    }
    window.translationHost(base);
    $('params').click();
    const help = $('serialConfig').querySelector('details');
    check(help && $('serialIntro').offsetHeight && !help.open,'local communication help visible without covering fields');
    help.querySelector('summary').click();
    check(help.open && $('serialMeaning').textContent.includes('8N1') && $('serialMeaning').textContent.includes('无校验'),'explain default frame');
    const edit = (key,value) => {$(key).value=value;$(key).dispatchEvent(new Event('change'));};
    edit('bits','7');edit('parity','E');
    check($('serialMeaning').textContent.includes('7E1') && $('serialMeaning').textContent.includes('偶校验') &&
      $('serialConfig').scrollWidth <= $('serialConfig').clientWidth,'frame explanation follows draft');
    help.querySelector('summary').click();
    check(!calls.length,'editing serial settings must not send changes');
    window.translationHost({...base,dark:true});
    check($('serialSummary').textContent.includes('7E1') && !$('confirmSerial').disabled,'draft survives host refresh');
    $('cancelSerial').click();
    $('params').click();
    check($('bits').value==='8' && $('parity').value==='N' && $('confirmSerial').disabled,'cancel discards changes');
    edit('flow','hardware');
    $('serialConfig').querySelector('.closeDialog').click();
    $('params').click();
    check($('flow').value==='none' && !calls.length,'close discards changes');
    edit('bits','7');edit('encoding','gbk');
    rejectSerial=true;
    $('confirmSerial').click();$('confirmSerial').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check(calls.length===1 && $('serialConfig').open && $('bits').value==='7' && !$('confirmSerial').disabled &&
      toasts.at(-1)==='保存失败' && !document.body.innerText.includes('保存失败'),'failed save keeps draft and permits retry');
    rejectSerial=false;
    $('confirmSerial').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    const saved=calls.at(-1);
    check(!$('serialConfig').open && calls.length===2 && saved.action==='setSerialOptions' &&
      saved.options.bits==='7' && saved.options.encoding==='gbk' && saved.options.flow==='none' &&
      saved.options.stops==='1' && saved.options.parity==='N','confirm submits all fields once');
    check($('params').textContent.trim()==='通信参数' && $('serialConfigTitle').textContent==='通信参数','communication settings entry');
    const connected={...base,port:'COM12',ports:['COM12'],profileKey:'usb:ABC',baud:9600,serialOptions:saved.options};
    window.translationHost(connected);
    $('params').click();
    check($('probeBaud').getBoundingClientRect().bottom <= $('resetSerial').getBoundingClientRect().top,
      'collapsed help keeps baud probe visible');
    const beforeProbe = $('serialConfig').getBoundingClientRect().height;
    silentPort = true;
    $('probeBaud').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    window.translationHost({...connected,received:2});
    check(toasts.filter(t=>t===noData).length===1 && !document.body.innerText.includes(noData) &&
      $('serialConfig').getBoundingClientRect().height===beforeProbe && $('serialBaud').value==='9600' &&
      !$('probeBaud').disabled,'silent device uses one toast without banner or draft change');
    silentPort = false;
    const beforeReset=calls.length;
    $('resetSerial').click();
    check($('serialBaud').value==='115200' && $('bits').value==='8' && $('encoding').value==='utf-8' &&
      calls.length===beforeReset,'defaults are only a draft');
    $('probeBaud').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check(calls.at(-1).action==='probeBaud' && calls.at(-1).profileKey==='usb:ABC' &&
      $('serialBaud').value==='57600' && $('baud').value==='9600','detected baud waits for confirmation');
    $('cancelSerial').click();
    $('params').click();
    check($('serialBaud').value==='9600' && $('bits').value==='7','discard detected baud and defaults');
    $('resetSerial').click();
    $('confirmSerial').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check(calls.at(-1).action==='setSerialOptions' && calls.at(-1).baud===115200 &&
      calls.at(-1).options.encoding==='utf-8' && calls.at(-1).profileKey==='usb:ABC','apply defaults to current device only');
    $('params').click();
    edit('bits','6');
    window.translationHost({...connected,profileKey:'usb:XYZ',baud:230400});
    check(!$('serialConfig').open || ($('bits').value!=='6' && $('serialBaud').value==='230400'),'discard draft after device swap');
    $('serialConfig').close();
    window.translationHost(live);
    $('params').click();
    help.querySelector('summary').click();
    check(help.open && $('serialMeaning').offsetHeight && $('serialMeaning').textContent.includes('8N1'),'help available during capture');
    help.querySelector('summary').click();
    check($('bits').disabled && $('probeBaud').disabled && $('serialBaud').disabled && !$('confirmSerial').offsetWidth,'read-only when capturing');
    $('serialConfig').querySelector('.closeDialog').click();
    window.translationHost({...base,ready:false,envChecking:true});
    check($('pickEsptool').disabled && $('sideEnv').textContent.includes('检测中'),'initial detection');
    window.translationHost({...base,ready:false,scanning:true,env:{...base.env,esptool:{ok:true,version:'5.7.0'}}});
    check($('sideEnv').textContent.includes('5.7.0') && !$('flashEnvWarn').offsetHeight,'scan blocks tool status');
    check($('refresh').disabled && $('refresh').textContent.includes('扫描中'),'scan feedback');
    window.translationHost(base);
    $('openEnv').click();
    check($('openEnv').textContent.trim()==='环境设置' && $('sideEnvTitle').textContent==='环境设置' &&
      !$('pickEsptool').closest('.toolbar') && $('sideEnv').contains($('pickEsptool')) &&
      $('pickEsptool').offsetWidth && document.querySelectorAll('[data-tool=pickEsptool]').length===1,'single tool picker in environment settings');
    $('sideEnv').querySelector('.closeDialog').click();
    $('refresh').click();
    check(calls.some(x=>x.action==='refreshPorts'),'scan action');
    window.translationHost({...base,ports:['COM3'],port:'COM3',
      scan:{platform:'Windows',ports:[{path:'COM3',kind:'蓝牙虚拟串口'}],usable_ports:[]},
      deviceInfo:{security:{flashEncryption:'enabled',secureBoot:'Disabled'}}});
    check($('scanDiagnosis').textContent.includes('USB') && $('scanPorts').textContent.includes('蓝牙') &&
      $('port').value==='COM3','non-USB serial ports remain selectable');
    check($('deviceInfoBox').textContent.includes('已启用') &&
      $('deviceInfoBox').textContent.includes('未启用'),'security values shown even without chip or flash');
    window.translationHost({...base,ports:['COM12'],port:'COM12',notice:'扫描完成，发现 1 个串口'});
    check($('port').value==='COM12' && !$('refresh').disabled && !$('notice') && !document.body.innerText.includes('扫描完成'),'scan must not leave a banner');
    check(['start','stop'].every(id=>$('viewLogs').contains($(id)) && $(id).offsetWidth),'capture controls inside logs');
    check(!$('start').disabled && $('stop').disabled,'ready to capture');
    check(['params','openDevice','openEnv'].every(id=>$(id).closest('.toolbar') &&
      ($(id).compareDocumentPosition($('status')) & Node.DOCUMENT_POSITION_FOLLOWING)),'tools before capture status');
    check($('sideOverview').firstElementChild.contains($('record')) && $('sideOverview').firstElementChild.contains($('openHistory')),'save and history above overview stats');
    check($('bauds').value==='115200' && $('bauds').offsetWidth,'default preset selected');
    $('bauds').value='921600'; $('bauds').dispatchEvent(new Event('change'));
    check($('baud').value==='921600' && calls.at(-1).baud===921600,'choose baud preset');
    $('baud').value='256000'; $('baud').dispatchEvent(new Event('change'));
    check($('bauds').value==='' && calls.at(-1).baud===256000,'custom baud');
    const callCount = calls.length;
    $('baud').value='4000001'; $('baud').dispatchEvent(new Event('change'));
    check(calls.length===callCount && $('baud').value==='115200' && $('bauds').value==='115200','reject invalid baud');
    check(toasts.at(-1).includes('波特率') && !document.querySelector('.errbar,.dialogError'),'validation toast without top banners');
    $('start').click();
    check(calls.at(-1).action==='start','start capture');
    for (const theme of ['dark','light','dark']){
      window.__facSetTheme(theme);
      const dark=theme==='dark';
      check(getComputedStyle(document.querySelector('.toolbar')).backgroundColor===(dark?'rgb(26, 32, 41)':'rgb(255, 255, 255)') &&
        getComputedStyle(document.querySelector('.flash-card')).backgroundColor===(dark?'rgb(26, 32, 41)':'rgb(255, 255, 255)'),theme+' serial and firmware');
    }
    window.translationHost(base);
    check($('start').disabled && $('save').disabled && $('port').textContent.includes('未发现'),'empty');
    window.translationHost({...live,frames:[row(1),row(2)]});
    check($('loglist').clientHeight > 120 && $('trend').hidden === false && !$('trend').offsetHeight,'layout');
    check($('start').disabled && !$('stop').disabled,'capturing');
    check($('baud').disabled && $('bauds').disabled,'lock both baud inputs');
    check($('status').classList.contains('live') && $('status').textContent.includes('采集中'),'capture indicator');
    const selectedTab=document.querySelector('.viewtab.on');
    check(parseFloat(getComputedStyle(selectedTab).fontSize)>=14 && Number(getComputedStyle(selectedTab).fontWeight)>=700,'emphasize selected tab');
    check(['start','stop','pause','autoScroll'].every(id=>$(id).closest('.log-header') &&
      ($(id).compareDocumentPosition($('countText')) & Node.DOCUMENT_POSITION_FOLLOWING)),'capture actions before count');
    check(['importLog','scope','copyRows','save','clear'].every(id=>$(id).closest('.filter-row')?.contains($('levelChips'))),'log actions beside level filters');
    check(document.querySelector('.main').scrollWidth <= document.querySelector('.main').clientWidth,'log actions fit');
    $('stop').click();
    check(calls.at(-1).action==='stop','stop capture');
    for(const [trigger,dialog] of [['params','serialConfig'],['openDevice','sideDevice'],['openEnv','sideEnv']]){
      $(trigger).click();
      check($(dialog).open && $(dialog).clientHeight<=innerHeight && $(dialog).scrollWidth<=$(dialog).clientWidth,dialog+' layout');
      $(dialog).querySelector('.closeDialog').click();
      check(!$(dialog).open,dialog+' close');
    }
    check(!calls.some(x=>x.action==='readDeviceInfo'),'opening should not reset device');
    if (!$('expandSide').offsetWidth) $('toggleSide').click();
    check($('expandSide').offsetWidth && $('expandSide').offsetWidth<=32,'rail');
    $('focus').click();
    check($('start').offsetWidth && $('stop').offsetWidth,'capture controls in focus mode');
    $('focus').click();
    check($('expandSide').offsetWidth,'focus preserves collapse');
    $('expandSide').click();
    check($('sideOverview').offsetWidth,'restore overview');
    $('toggleSide').click();
    const second = $('loglist').lastElementChild;
    window.translationHost({...live,frames:[row(3)],cursor:2,firstSeq:2});
    check(second === $('loglist').firstElementChild && $('loglist').childElementCount===2,'keep rows across delta');
    window.translationHost({...live,frames:[],levelFilter:'error'});
    check($('loglist').textContent.includes('筛选') && $('save').disabled,'empty filter');
    $('scope').value='all';$('scope').dispatchEvent(new Event('change'));
    check(!$('save').disabled,'all export');
    window.translationHost({...live,paused:true,keyword:'连接',frames:[row(4)]});
    check(document.querySelector('mark') && $('pause').textContent==='继续显示','pause and highlight');
    $('focus').click(); check(document.body.classList.contains('focus'),'focus'); $('focus').click();
    window.translationHost({...live,frames:[row(4)],tags:{test:2},levels:{info:2},autoSave:true});
    check($('record').type==='checkbox' && $('record').checked,'auto save on by default');
    $('record').click();
    check(calls.at(-1).action==='record' && calls.at(-1).value===false,'disable auto save');
    check($('autoScroll').type==='checkbox' && $('autoScroll').checked,'follow latest checkbox');
    $('autoScroll').click();
    check(calls.at(-1).action==='autoScroll' && calls.at(-1).value===false,'disable follow');
    const checkRate = (active,hidden) => {
      const tabs = document.querySelector('.toolbar .viewtabs').getBoundingClientRect();
      const rate = $(active).getBoundingClientRect();
      check($(active).closest('.toolbar') && rate.width && !$(hidden).offsetWidth &&
        rate.left >= tabs.right && rate.top < tabs.bottom && rate.bottom > tabs.top &&
        rate.right <= innerWidth, active+' follows tabs on the same row');
    };
    checkRate('baud','flashBaud');
    for(const id of ['params','openDevice','openEnv'])check($(id).querySelector('svg'),'action icon '+id);
    window.translationHost({...live,frames:Array.from({length:100},(_,i)=>row(i+1)),totalFrames:100,tags:{test:100},levels:{info:100}});
    const list=$('loglist');
    check(list.scrollTop>0,'follow scrolls to latest');
    list.scrollTop=0;
    list.dispatchEvent(new Event('scroll'));
    check(!$('autoScroll').checked && calls.at(-1).value===false,'scroll up cancels follow');
    $('autoScroll').click();
    check(list.scrollTop + list.clientHeight >= list.scrollHeight-1 && calls.at(-1).value,'resume follow immediately');
    $('openHistory').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check($('historyDialog').open && $('historyList').textContent.includes('COM12'),'history list during capture');
    $('historyList').querySelector('button').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check($('historyText').textContent.includes('<b>原文</b>') && !$('historyText').querySelector('b'),'safe history text');
    $('historyNext').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check($('historyText').textContent==='第二页' && $('historyNext').disabled,'history next');
    $('historyPrev').click();
    await new Promise(resolve=>setTimeout(resolve,0));
    check($('historyText').textContent.includes('第一行'),'history previous');
    $('historyDialog').close();
    check(!calls.some(x=>x.action==='importLog') && calls.filter(x=>x.action==='stop').length===1,'history preserves capture');
    $('tagBars').querySelector('button').click();
    check(calls.some(x=>x.action==='setModule' && x.tag==='test'),'exact module shortcut');
    $('exclude').value='ping|pong'; $('exclude').dispatchEvent(new Event('input'));
    await new Promise(resolve=>setTimeout(resolve,300));
    check(calls.some(x=>x.action==='search' && x.exclude==='ping|pong'),'exclude terms');
    window.translationHost({...live,frames:[],tagFilter:'test',exclude:'ping|pong'});
    $('resetFilters').click();
    check(!$('exclude').value && !$('search').value && calls.at(-1).action==='resetFilters','filter reset');
    $('sendText').value='test';$('sendNow').click();
    check(calls.some(x=>x.action==='send' && x.text==='test'),'send bridge');
    const noise = seq => ({...row(seq),raw:'[80 00 80 00]',text:'非文本数据',noiseBytes:512,
      noiseHex:'[80 00 80 00]',bytesHex:'80 00 80 00'});
    const noisy = {...live,baud:921600,sessionBaud:921600,frames:[noise(201),noise(202)]};
    window.translationHost(noisy);
    window.translationHost({...noisy,frames:[noise(203)],firstSeq:201,cursor:202});
    check(!list.innerText.includes('80 00') && list.querySelectorAll('.logrow').length===3 &&
      [...list.children].filter(el=>el.offsetHeight).length===1,'compact repeated non-text frames');
    check(toasts.filter(t=>t.includes('921600') && t.includes('波特率')).length===1,'one baud hint per session');
    $('rawBytes').click();
    check(list.innerText.includes('80 00 80 00') && list.lastElementChild.offsetHeight,'inspect original bytes');
    $('rawBytes').click();
    window.translationHost({...noisy,showNoise:true});
    check(list.innerText.includes('[80 00 80 00]'),'explicit HEX mode preserves noise');
    const jsonRow = (seq,text) => ({...row(seq),raw:'I (1) wifi: '+text,text,bytesHex:'7b 7d'});
    const json = JSON.stringify({name:'设备</summary><img src=x>',items:[true,null,{nested:'} " {'}]}).replace('true','1234567890123456789,true');
    const payload = jsonRow(300,'[INFO] received '+json+' tail [1,2]');
    window.translationHost({...live,frames:[payload,jsonRow(301,'broken {bad}')]});
    const first = list.firstElementChild;
    check(first.querySelectorAll('.json-toggle').length===2 && !list.querySelector('img'),'embedded JSON, safe escaping');
    check(first.querySelector('.json-key') && !list.lastElementChild.querySelector('.json-toggle'),'highlight JSON only');
    const show = first.querySelector('.json-toggle');
    show.click();
    check(first.querySelector('.json-tree details') && first.querySelector('.json-tree').textContent.includes('1234567890123456789') &&
      !first.querySelector('img') && !$('autoScroll').checked,'expand with exact numbers, no scroll jump');
    first.querySelector('.json-copy').click();
    check(calls.at(-1).action==='copy' && calls.at(-1).text===json,'copy only original payload');
    window.translationHost({...live,autoScroll:false,frames:[jsonRow(302,'ok')],cursor:301,firstSeq:300});
    check(show.getAttribute('aria-expanded')==='true' && first.querySelector('.json-tree'),'open view survives incremental updates');
    show.click();
    first.querySelector('.msg').click();
    check(calls.at(-1).text===payload.raw,'normal row copy retains metadata');
    $('rawBytes').click();
    check(!list.querySelector('.json-toggle') && list.textContent.includes('7b 7d'),'raw bytes stay raw');
    $('rawBytes').click();
    window.translationHost({...live,frames:[jsonRow(410,'payload: {'),jsonRow(411,'  "中文": [1, 2]')]});
    window.translationHost({...live,frames:[jsonRow(412,'}')],cursor:411,firstSeq:410});
    check(list.lastElementChild.querySelector('.json-toggle'),'multiline JSON across updates');
    list.lastElementChild.querySelector('.json-toggle').click();
    check(list.lastElementChild.querySelector('.json-tree').textContent.includes('中文'),'multiline tree');
    window.translationHost({...live,frames:[jsonRow(420,'broken {"oops":'),jsonRow(421,'ok {"next":1}')]});
    check(list.lastElementChild.querySelector('.json-toggle'),'recover after truncated message');
    window.translationHost({...base,env:{python:{ok:false},pyserial:{ok:false},esptool:{ok:false}}});
    check(!$('installAll') && !document.querySelector('[data-install]'),'disabled installer');
    window.translationHost({...base,env:{...base.env,pyserial:{ok:false,required:false}}});
    check(!$('installAll') && document.querySelector('[data-install=pyserial]'),'optional driver excluded from bulk install');
    window.translationHost({...base,env:{...base.env,pyserial:{ok:false,required:true}}});
    check($('installAll') && $('installAll').textContent.includes('1'),'required Windows driver remains installable');
    document.querySelector('[data-view=flash]').click();
    check(!$('start').offsetWidth && !$('stop').offsetWidth && $('port').offsetWidth,'shared port on flash tab');
    checkRate('flashBaud','baud');
    check(!$('status').classList.contains('live'),'stop clears capture highlight');
    check(parseFloat(getComputedStyle($('flashText')).fontSize)>=15 && parseFloat(getComputedStyle($('flashPct')).fontSize)>=20 &&
      $('progressWrap').offsetHeight>=16,'visible flash status and progress');
    const esp = {ok:true,path:'/ESP tools/bin/esptool',version:'5.7.0',source:'ESP-IDF'};
    window.translationHost({...base,env:{...base.env,esptool:esp}});
    check($('sideEnv').textContent.includes(esp.path) && $('sideEnv').textContent.includes('自动匹配') && !$('flashEnvWarn').offsetHeight,'auto tool path in environment');
    window.translationHost({...base,esptoolPath:esp.path,env:{...base.env,esptool:esp}});
    check($('sideEnv').textContent.includes('手动指定') && !$('viewFlash').innerText.includes(esp.path) &&
      !$('viewFlash').innerText.includes('esptool v5.7.0'),'no duplicate tool summary');
    for(const pct of [1.6,3.2,4.8,6.4,8,9.6,11.2,100]){
      window.translationHost({...base,flashStatus:'flashing',flashPercent:pct,flashText:'正在写入'});
      check($('flashPct').textContent===pct+'%' && $('progressBar').style.width===pct+'%' &&
        !$('progressWrap').classList.contains('done'),'live percentage '+pct);
    }
    window.translationHost({...base,flashStatus:'done',flashPercent:100,flashText:'烧录完成'});
    check($('progressWrap').classList.contains('done'),'completion acknowledged');
    const doneColor = getComputedStyle($('flashPct')).color;
    window.translationHost({...base,flashStatus:'error',flashText:'校验失败',flashPercent:100});
    check($('progressWrap').classList.contains('err') && getComputedStyle($('flashPct')).color!==doneColor,'failure distinct from success even at 100%');
    $('openEnv').click();
    const picker = $('pickEsptool');
    window.translationHost({...base,received:21});
    check(picker===$('pickEsptool'),'incoming log updates preserve the active tool picker');
    $('pickEsptool').click();
    document.querySelector('[data-tool=autoEsptool]').click();
    check(calls.some(x=>x.action==='pickEsptool') && calls.some(x=>x.action==='autoEsptool'),'tool controls');
    window.translationHost({...base,esptoolPath:'/old/esptool',env:{...base.env,esptool:{ok:false,detail:'路径失效'}}});
    check($('flashEnvWarn').offsetHeight && $('flashEnvWarn').textContent.includes('路径失效') && !$('pickEsptool').disabled && !document.querySelector('[data-install="esptool"]'),'expired path');
    window.translationHost({...base,flashStatus:'flashing'});
    check($('pickEsptool').disabled && document.querySelector('[data-tool=autoEsptool]').disabled && $('recheckEnv').disabled,'locked during flashing');
    $('sideEnv').querySelector('.closeDialog').click();
    window.translationHost(live);
    let confirmCalls=0;
    window.confirm=()=>{confirmCalls++;return false;};
    $('pickFw').click();
    check(!confirmCalls && calls.at(-1).action==='pickFirmware','local selection never requests exclusive access');
    $('detectChip').click();
    check(confirmCalls===1,'manual chip detection still needs port confirmation');
    const flash = {...base,ports:['COM12'],port:'COM12',firmwarePath:'firmware.bin'};
    window.translationHost({...flash,error:'解析失败'});
    window.translationHost({...flash,error:'解析失败',received:1});
    check(toasts.filter(t=>t==='解析失败').length===1 && !document.body.innerText.includes('解析失败') &&
      $('doFlash').disabled && $('status').title.includes('解析失败'),'state errors do not repeat or take up page space');
    $('flashAddr').value='custom';$('flashAddr').dispatchEvent(new Event('change'));
    window.translationHost({...flash,customAddress:true,flashAddress:''});
    check($('flashAddrCustom').offsetHeight,'custom address');
    const fw = {...flash,firmware:{ok:true,sha256:'abc',image_type:'app'},flashAddress:'0x10000'};
    window.translationHost(fw);
    check($('flashBaud') && $('flashBaud').value==='460800' && $('baud').value==='115200','separate flash default');
    $('flashBaud').value='921600';$('flashBaud').dispatchEvent(new Event('change'));
    check(calls.at(-1).action==='setFlashBaud' && calls.at(-1).baud===921600 && $('baud').value==='115200','flash rate isolated');
    await new Promise(resolve=>setTimeout(resolve,0));
    document.querySelector('[data-view=logs]').click();
    checkRate('baud','flashBaud');
    check($('baud').value==='115200','log baud retained after changing flash rate');
    document.querySelector('[data-view=flash]').click();
    checkRate('flashBaud','baud');
    check($('flashBaud').value==='921600','flash baud retained across tab switches');
    window.translationHost({...fw,flashBaud:921600,flashStatus:'flashing'});
    check($('cancelFlash').disabled,'cannot cancel before tool is attached');
    window.translationHost({...fw,flashBaud:921600,flashStatus:'flashing',canCancelFlash:true});
    check(!$('cancelFlash').disabled,'attached flash process is cancellable');
    $('cancelFlash').click();
    check(calls.at(-1).action==='cancelFlash','cancel sent to host');
    check($('flashBaud').disabled && $('flashBaud').value==='921600','flash rate locked while writing');
    window.translationHost({...fw,flashBaud:921600,preview:{baud:460800,sha256:'abc',address:'0x10000',image_type:'app'}});
    check($('doFlash').disabled,'stale speed preview');
    window.translationHost(fw);
    check(!$('doFlash').disabled && $('eraseFlash').offsetWidth && $('skipCheck').offsetWidth,'direct flash and advanced controls');
    $('doFlash').click();
    check(calls.at(-1).action==='flash' && !calls.some(x=>x.action==='previewFlash'),'manual preview optional');
    check($('viewFlash').scrollWidth <= $('viewFlash').clientWidth,'no horizontal overflow');
    const grid=document.querySelector('.flash-grid');
    check(grid.offsetWidth >= $('viewFlash').clientWidth-36,'full width');
    if(innerWidth>=1250)check(getComputedStyle(grid.querySelector('.info-grid')).gridTemplateColumns.split(' ').length>=4,'wide info');
    for(const invalid of [{chipMatch:false},{flashAddress:'0x10001'},{eraseFirst:true},{firmware:{...fw.firmware,sha256:''}}]){
      window.translationHost({...fw,...invalid});
      check($('doFlash').disabled,'unsafe direct flash '+JSON.stringify(invalid));
    }
    window.translationHost({...fw,preview:{baud:460800,sha256:'abc',command:'preview',address:'0x10000',image_type:'app'}});
    check(!$('doFlash').disabled,'valid preview');
    window.translationHost({...fw,preview:{sha256:'old'}});
    check($('doFlash').disabled,'stale preview');
    check($('eraseFirst').disabled && !$('flashAddr').disabled,'app must preserve bootloader');
    const full = {...fw, firmware:{...fw.firmware,image_type:'merged',app_offset:'0x10000'},flashAddress:'0x0',chipMatch:true};
    window.translationHost(full);
    check(!$('doFlash').disabled,'direct full image');
    check($('flashWarning').textContent.includes('0x0') && $('flashWarning').textContent.includes('偏移') &&
      $('flashWarning').textContent.includes('0x10000'),'explain why merged image must start at zero');
    window.translationHost({...full,firmware:{...full.firmware,app_offset:'0x20000'}});
    check($('flashWarning').textContent.includes('0x20000'),'use the actual partition offset');
    check($('flashAddr').disabled && $('flashAddr').value==='0x0' && $('skipCheck').disabled &&
      !$('eraseFirst').disabled && $('imageType').textContent.includes('整包'),'full image needs locked address');
    window.translationHost({...full,preview:{baud:460800,sha256:'abc',address:'0x10000',image_type:'merged'}});
    check($('doFlash').disabled,'wrong preview offset');
    window.translationHost({...full,preview:{baud:460800,sha256:'abc',address:'0x0',image_type:'merged'}});
    check(!$('doFlash').disabled,'valid full preview');
    window.translationHost({...full,flashAddress:'0x10000'});
    check($('previewFlash').disabled,'wrong full offset');
    window.translationHost({...full,flashStatus:'done',flashOp:'flash'});
    check($('resumeLogs').offsetWidth,'resume action after flash');
    $('resumeLogs').click();
    check($('start').offsetWidth && !$('viewFlash').offsetWidth && calls.at(-1).action==='start','resume switches to logs and starts');
    document.body.dataset.result='PASS';
  } catch (error) { document.body.dataset.result=error.stack; }
})();
"""
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "serial.html"
    path.write_text(page.replace("</body>", "<script>" + checks + "</script></body>"), encoding="utf-8")
    for size in ["850,617", "700,670", "1280,780", "1720,940"]:
        result = subprocess.run([browser, "--headless", "--disable-gpu", "--no-first-run",
            "--user-data-dir=" + str(Path(tmp) / "profile"), "--window-size=" + size,
            "--virtual-time-budget=2000", "--dump-dom", path.as_uri()],
            capture_output=True, encoding="utf-8", timeout=35)
        match = re.search('data-result="([^"]*)"', result.stdout)
        report = html.unescape(match[1]) if match else result.stderr[-1000:]
        print(size, report)
        if result.returncode or report != "PASS":
            raise SystemExit(1)

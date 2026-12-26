import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:excel/excel.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Realtor Saver',
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        builder: (c, w) => Directionality(textDirection: TextDirection.rtl, child: w!),
        home: const Home(),
      );
}

const _ua = 'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36';

// Extracts: name, biography, profile photo from the realtor page.
const _js = r'''
(function(){
  function q(sel,root){return (root||document).querySelector(sel);}
  function t(sel,root){var e=q(sel,root);return e?(e.innerText||e.textContent||'').replace(/\s+/g,' ').trim():'';}
  var bt=((document.title||'')+' '+(document.body?document.body.innerText:'')).toLowerCase().slice(0,3000);
  var blocked=/security verification|v.rification de s.curit.|just a moment|verify you are human|checking your browser|performing security/.test(bt);
  var card=q('#realtorDetailsCard');
  if(blocked||!card){return JSON.stringify({blocked:blocked,hasCard:!!card,name:'',bio:'',photo:''});}
  var name=t('.realtorCardName h1',card);
  var pos=t('.realtorCardTitle',card);
  var addr=t('.realtorCardAddress',card);
  var corp=t('.realtorCardCorpName',card);
  var edu=t('.realtorCardEducation',card);
  var imgEl=q('img.realtorCardImage',card);
  var photo=imgEl?(imgEl.currentSrc||imgEl.src):'';
  var web=card.querySelector('a.websiteLink,a[class*="ebsiteLink"]');
  var hasWebsite=!!web&&!!(web.offsetWidth||web.offsetHeight||web.getClientRects().length);
  var lines=[];
  function add(v){v=(v||'').replace(/\s+/g,' ').trim();if(v&&lines.indexOf(v)<0)lines.push(v);}
  add(pos);
  add(addr);
  add(corp);
  add(edu);
  [].forEach.call(card.querySelectorAll('.realtorCardFaxCon'),function(f){
    var n=t('.realtorCardPhone',f);
    if(n)add('Fax: '+n);
  });
  var phones=[];
  [].forEach.call(card.querySelectorAll('a[href^="tel:"]'),function(a){
    var v=a.getAttribute('href').replace('tel:','').trim();
    if(v&&phones.indexOf(v)<0)phones.push(v);
  });
  if(phones.length)lines.push(phones.join(' | '));
  return JSON.stringify({blocked:false,hasCard:true,hasWebsite:hasWebsite,name:name,bio:lines.join('\n').trim(),photo:photo});
})()
''';

// Finds agent profile links on a listing page (and detects the security check)
const _agentsJs = r'''
(function(){
  var bt=((document.title||'')+' '+(document.body?document.body.innerText:'')).toLowerCase().slice(0,3000);
  var blocked=/security verification|v.rification de s.curit.|just a moment|verify you are human|checking your browser|performing security/.test(bt);
  var out=[];
  [].forEach.call(document.querySelectorAll('a[href*="/agent/"]'),function(a){
    var h=a.href.split('?')[0].split('#')[0];
    if(/\/agent\/\d+/.test(h)&&out.indexOf(h)<0)out.push(h);
  });
  var hasWeb=false;
  [].forEach.call(document.querySelectorAll('a'),function(a){
    if(hasWeb)return;
    var c=String(a.className||''),tx=(a.innerText||a.textContent||'').replace(/\s+/g,' ').trim();
    if(!(/website/i.test(c)||/^website$/i.test(tx)))return;
    if(a.closest('[class*="fficeCard"],[id*="ffice"]'))return;
    if(!a.closest('[class*="ealtor"],[class*="gent"]'))return;
    if(a.offsetWidth||a.offsetHeight||a.getClientRects().length)hasWeb=true;
  });
  return JSON.stringify({blocked:blocked,links:out,hasWebsite:hasWeb});
})()
''';


// Reads the list of houses on a search-results page (25 per page) + pagination state
const _cardsJs = r'''
(function(){
  var out=[];
  [].forEach.call(document.querySelectorAll('a.listingDetailsLink'),function(a){
    var h=a.href.split('?')[0].split('#')[0];
    var m=h.match(/\/real-estate\/(\d+)/);
    if(!m)return;
    for(var i=0;i<out.length;i++){if(out[i].id===m[1])return;}
    out.push({id:m[1],href:h});
  });
  var nx=document.getElementById('lnkNextResultsPage');
  var sel=document.getElementById('ddlResultsPages');
  return JSON.stringify({cards:out,nextOk:!!nx&&!/disabled/.test(nx.className),page:sel?sel.value:''});
})()
''';

// Clicks / checks the heart (favourite) icon of a house card on the list page
const _heartJs = r'''
(function(id,mode){
  var els=[].slice.call(document.querySelectorAll('a.favouriteIcon'));
  var a=els.filter(function(e){return (e.getAttribute('data-value')||'').indexOf(id+'_')===0;})[0];
  if(!a)return 'nocard';
  var img=a.querySelector('img');
  var empty=!img||/empty/i.test(img.src||'');
  if(mode==='check')return empty?'empty':'full';
  if(!empty)return 'already';
  a.click();
  return 'clicked';
})('__ID__','__MODE__')
''';

// Injected into the in-app browser: detects the "favourite" (heart) click
const _hookJs = r'''
(function(){
  if(window.__rsHooked)return; window.__rsHooked=true;
  function send(o){try{RS.postMessage(JSON.stringify(o));}catch(e){}}
  var favRe=/favou?rite|heart|wish ?list|watch ?list/i;
  function cls(el){var c=el.className;return (c&&c.baseVal!==undefined)?c.baseVal:(c||'');}
  function hint(el){
    return cls(el)+' '+(el.id||'')+' '+(el.getAttribute('aria-label')||'')+' '+(el.getAttribute('title')||'')+' '+(el.getAttribute('data-testid')||'')+' '+(el.getAttribute('data-bind')||'');
  }
  function isHeart(el){var h=hint(el);return favRe.test(h)&&!/search/i.test(h);}
  function pressed(el){
    var im=el.querySelector?el.querySelector('img'):null;
    if(im&&/heart/i.test(im.src||''))return /empty/i.test(im.src)?false:true;
    var a=el.getAttribute('aria-pressed');
    if(a==='true')return true;
    if(a==='false')return false;
    var h=hint(el)+' '+(el.parentElement?hint(el.parentElement):'');
    if(/(^|[\s_-])(active|selected|saved|filled|checked|isfavou?rite)([\s_-]|$)/i.test(h))return true;
    return null;
  }
  function onListing(){return /\/real-estate\/\d+/.test(location.pathname);}
  function listingUrl(el){
    var dv=el.getAttribute('data-value')||'';
    var mm=dv.match(/^(\d+)_/);
    if(mm){var la=document.querySelector('a[href*="/real-estate/'+mm[1]+'"]');if(la)return la.href.split('?')[0].split('#')[0];}
    if(onListing())return location.href.split('?')[0].split('#')[0];
    var n=el;
    for(var i=0;i<10&&n;i++){
      var a=n.querySelector&&n.querySelector('a[href*="/real-estate/"]');
      if(a)return a.href.split('?')[0].split('#')[0];
      n=n.parentElement;
    }
    return '';
  }
  function agents(){
    var o=[];
    [].forEach.call(document.querySelectorAll('a[href*="/agent/"]'),function(a){
      var h=a.href.split('?')[0].split('#')[0];
      if(/\/agent\/\d+/.test(h)&&o.indexOf(h)<0)o.push(h);
    });
    return o;
  }
  document.addEventListener('click',function(ev){
    var el=ev.target,found=null;
    for(var i=0;i<5&&el&&el!==document;i++){
      if(el.nodeType===1&&isHeart(el)){found=el;break;}
      el=el.parentElement;
    }
    if(!found)return;
    var before=pressed(found);
    setTimeout(function(){
      send({t:'heart',hint:hint(found).replace(/\s+/g,' ').slice(0,120),before:before,after:pressed(found),
            listing:listingUrl(found),agents:onListing()?agents():[],page:location.href});
    },1500);
  },true);
  var of=window.fetch;
  if(of){window.fetch=function(a,b){
    try{var u=(a&&a.url)||a;var m=(b&&b.method)||(a&&a.method)||'GET';
      if(m!=='GET'||favRe.test(String(u)))send({t:'req',u:String(u).slice(0,200),m:m});}catch(e){}
    return of.apply(this,arguments);};}
  var xo=XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open=function(m,u){
    try{if(m!=='GET'||favRe.test(String(u)))send({t:'req',u:String(u).slice(0,200),m:m});}catch(e){}
    return xo.apply(this,arguments);};
})();
''';

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final ctrl = TextEditingController();
  late final WebViewController wc; // extraction view (shown as a panel while working)
  late final WebViewController browser; // the user's realtor.ca browser
  List<Map<String, dynamic>> history = [];
  List<Map<String, dynamic>> linkLog = [];
  final List<String> reqLog = [];
  final List<Map<String, dynamic>> _queue = [];
  bool _qRunning = false;
  bool busy = false;
  String status = '';
  String? savePath;
  bool verifying = false;
  Completer<String>? _imgWait;
  int tab = 0;
  bool bulkRunning = false;
  bool _stopBulk = false;
  final bulkCtrl = TextEditingController(text: '50');
  int bSaved = 0, bChecked = 0, bWeb = 0, bFail = 0, bDup = 0, bTarget = 0, bPage = 1;
  String bNow = '';
  final Set<String> skipped = {};
  String browserUrl = 'https://www.realtor.ca';
  static const _ch = MethodChannel('realtor/share');

  @override
  void initState() {
    super.initState();
    wc = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(_ua)
      ..addJavaScriptChannel('ImgChannel', onMessageReceived: (m) {
        if (!(_imgWait?.isCompleted ?? true)) _imgWait!.complete(m.message);
      });
    browser = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(_ua)
      ..addJavaScriptChannel('RS', onMessageReceived: (m) => _onBrowserMsg(m.message))
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (r) {
          final s = Uri.tryParse(r.url)?.scheme ?? '';
          final ok = s == 'http' || s == 'https' || s == 'about' || s == 'blob' || s == 'data';
          return ok ? NavigationDecision.navigate : NavigationDecision.prevent;
        },
        onPageFinished: (u) {
          browser.runJavaScript(_hookJs);
          if (mounted) setState(() => browserUrl = u);
        },
        onUrlChange: (c) {
          if (mounted && c.url != null) setState(() => browserUrl = c.url!);
        },
      ))
      ..loadRequest(Uri.parse('https://www.realtor.ca'));
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'shared') _onShared(c.arguments as String);
    });
    () async {
      await _loadHistory();
      await _loadSettings();
      await _loadLinks();
      await _loadSkipped();
      try {
        final t = await _ch.invokeMethod<String>('getInitial');
        if (t != null) _onShared(t);
      } catch (_) {}
    }();
  }

  void _onShared(String t) {
    if (!mounted) return;
    setState(() {
      tab = 1;
      ctrl.text = t;
    });
    if (busy) {
      setState(() => status = 'در حال پردازش لینک قبلی... لینک جدید تو کادر گذاشته شد.');
      return;
    }
    if (RegExp(r'https?://\S+').hasMatch(t)) process();
  }

  // ---------- link log (for the "last 24/48/72 hours" text file) ----------
  Future<void> _loadLinks() async {
    final f = await _file('links.json');
    if (await f.exists()) {
      final l = jsonDecode(await f.readAsString()) as List;
      setState(() => linkLog = l.cast<Map<String, dynamic>>());
    }
  }

  Future<void> _logLink(String url, String kind) async {
    if (linkLog.any((e) => e['url'] == url)) return;
    linkLog.insert(0, {'url': url, 'time': DateTime.now().toIso8601String(), 'kind': kind});
    await (await _file('links.json')).writeAsString(jsonEncode(linkLog));
  }

  Future<void> exportLinks(int hours) async {
    final cut = DateTime.now().subtract(Duration(hours: hours));
    final urls = <String>[];
    for (final e in linkLog.reversed) {
      final t = DateTime.tryParse('${e['time']}');
      final u = '${e['url']}';
      if (t != null && t.isAfter(cut) && !urls.contains(u)) urls.add(u);
    }
    if (urls.isEmpty) {
      return setState(() => status = 'تو $hours ساعت اخیر لینکی ثبت نشده.');
    }
    try {
      if (savePath != null && !(await Permission.manageExternalStorage.isGranted)) {
        await Permission.manageExternalStorage.request();
      }
      final base = Directory(await _baseDir());
      await base.create(recursive: true);
      final n = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final f = File(
          '${base.path}/Links_${hours}h_${n.year}-${two(n.month)}-${two(n.day)}_${two(n.hour)}-${two(n.minute)}.txt');
      await f.writeAsBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(urls.join('\r\n'))], flush: true);
      setState(() => status = '✅ ${urls.length} لینک (${hours} ساعت اخیر) ذخیره شد:\n${f.path}');
    } catch (err) {
      setState(() => status = '❌ فایل لینک‌ها ذخیره نشد: $err');
    }
  }

  // ---------- browser events ----------
  void _addLog(String s) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    reqLog.add('${two(n.hour)}:${two(n.minute)}:${two(n.second)} $s');
    if (reqLog.length > 80) reqLog.removeAt(0);
  }

  void _onBrowserMsg(String raw) {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (m['t'] == 'req') {
      _addLog('${m['m']} ${m['u']}');
    } else if (m['t'] == 'heart') {
      _addLog('♥ before=${m['before']} after=${m['after']} [${m['hint']}] listing=${m['listing']}');
      if (bulkRunning) return; // hearts clicked by the auto mode itself
      if (m['after'] == false || m['before'] == true) return; // un-favourited
      var listing = (m['listing'] ?? '').toString();
      if (listing.isEmpty && RegExp(r'/real-estate/\d+').hasMatch(browserUrl)) {
        listing = browserUrl.split('?').first.split('#').first;
      }
      if (listing.isEmpty) {
        setState(() => status = 'لینک خانه رو پیدا نکردم. از دکمه‌ی «ذخیره‌ی این صفحه» استفاده کن.');
        return;
      }
      _enqueueFav(listing);
    }
  }

  Future<void> _manualCapture() async {
    final url = browserUrl.split('?').first.split('#').first;
    if (RegExp(r'/agent/\d+').hasMatch(url)) {
      final r = await processUrl(url);
      if (r == 'saved' || r == 'dup') _logLink(url, 'manual');
      return;
    }
    if (RegExp(r'/real-estate/\d+').hasMatch(url)) return _enqueueFav(url);
    setState(() => status = 'اول صفحه‌ی یه خانه (یا یه ریلتور) رو باز کن.');
  }

  void _enqueueFav(String listing) {
    if (bulkRunning) {
      setState(() => status = 'حالت خودکار فعاله؛ بعد از پایانش امتحان کن.');
      return;
    }
    if (history.any((e) => e['source'] == listing)) {
      setState(() => status = 'این خانه قبلاً پردازش شده.');
      return;
    }
    if (_queue.any((j) => j['listing'] == listing)) return;
    _queue.add({'listing': listing});
    setState(() => status = '❤️ خانه به صف اضافه شد...');
    if (!_qRunning) _runQueue();
  }

  Future<void> _runQueue() async {
    _qRunning = true;
    while (_queue.isNotEmpty && !bulkRunning) {
      while (busy) {
        await Future.delayed(const Duration(seconds: 1));
      }
      final listing = _queue.removeAt(0)['listing'] as String;
      final r = await _handleHouse(listing);
      final res = r['result'];
      if (res == 'saved' || res == 'dup') {
        await _logLink(listing, 'favorite'); // only complete/valid houses go to the links list
      }
    }
    _qRunning = false;
  }

  // Opens a house, skips it if the realtor has a website, otherwise extracts the realtor(s).
  // result: 'saved' | 'dup' | 'website' | 'noagent' | 'fail'
  Future<Map<String, dynamic>> _handleHouse(String listing, {int? maxNew}) async {
    final info = await _agentsFromListing(listing);
    final links = (info['links'] as List).cast<String>();
    if (info['hasWebsite'] == true) {
      setState(() => status = '🌐 ریلتور این خانه وبسایت داره؛ ذخیره نشد.');
      return {'result': 'website', 'newCount': 0};
    }
    if (links.isEmpty) {
      setState(() => status = '⚠️ ریلتوری تو صفحه‌ی این خانه پیدا نشد:\n$listing');
      return {'result': 'noagent', 'newCount': 0};
    }
    var newCount = 0, dup = 0, web = 0;
    for (final a in links) {
      if (maxNew != null && newCount >= maxNew) break;
      final r = await processUrl(a, source: listing);
      if (r == 'saved') {
        newCount++;
      } else if (r == 'dup') {
        dup++;
      } else if (r == 'website') {
        web++;
      }
    }
    final res = newCount > 0 ? 'saved' : dup > 0 ? 'dup' : web > 0 ? 'website' : 'fail';
    return {'result': res, 'newCount': newCount};
  }

  Future<Map<String, dynamic>> _agentsFromListing(String url) async {
    setState(() {
      busy = true;
      status = 'در حال باز کردن صفحه‌ی خانه...';
    });
    await wc.loadRequest(Uri.parse(url));
    var calm = 0;
    var last = <String, dynamic>{'links': <String>[], 'hasWebsite': false};
    for (var i = 0; i < 150; i++) {
      await Future.delayed(const Duration(seconds: 1));
      try {
        await wc.runJavaScript('window.scrollTo(0, document.body.scrollHeight/2)');
      } catch (_) {}
      try {
        var r = (await wc.runJavaScriptReturningResult(_agentsJs)).toString();
        if (r.startsWith('"')) r = jsonDecode(r) as String;
        final m = jsonDecode(r) as Map<String, dynamic>;
        if (m['blocked'] == true) {
          calm = 0;
          if (!verifying) {
            setState(() {
              verifying = true;
              status = '⚠️ سایت تأیید امنیتی خواسته. تو کادر پایین تیک «من ربات نیستم» رو بزن.';
            });
          }
          continue;
        }
        if (verifying) setState(() => verifying = false);
        calm++;
        final links = ((m['links'] as List?) ?? []).map((e) => e.toString()).toList();
        last = {'links': links, 'hasWebsite': m['hasWebsite'] == true};
        if (links.isNotEmpty && calm >= 3) break;
        if (calm >= 25) break;
      } catch (_) {}
    }
    verifying = false;
    setState(() => busy = false);
    return last;
  }

  // ---------- automatic mode: go through the list, save N realtors ----------
  Future<void> _loadSkipped() async {
    final f = await _file('skipped.json');
    if (await f.exists()) {
      skipped.addAll((jsonDecode(await f.readAsString()) as List).map((e) => e.toString()));
    }
  }

  Future<void> _addSkip(String url) async {
    skipped.add(url);
    await (await _file('skipped.json')).writeAsString(jsonEncode(skipped.toList()));
  }

  Future<Map<String, dynamic>?> _readList() async {
    try {
      var r = (await browser.runJavaScriptReturningResult(_cardsJs)).toString();
      if (r.startsWith('"')) r = jsonDecode(r) as String;
      return jsonDecode(r) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<String> _heart(String id, String mode) async {
    try {
      final js = _heartJs.replaceAll('__ID__', id).replaceAll('__MODE__', mode);
      final r = await browser.runJavaScriptReturningResult(js);
      return r.toString().replaceAll('"', '');
    } catch (_) {
      return 'err';
    }
  }

  void _bLog(String s) => setState(() => bNow = s);

  Future<void> startBulk() async {
    final n = int.tryParse(bulkCtrl.text.trim()) ?? 0;
    if (n <= 0) return setState(() => bNow = 'یه عدد معتبر بنویس');
    if (busy || bulkRunning) return;
    setState(() {
      bulkRunning = true;
      _stopBulk = false;
      bTarget = n;
      bSaved = 0;
      bChecked = 0;
      bWeb = 0;
      bFail = 0;
      bDup = 0;
      bNow = 'شروع...';
    });
    try {
      await _bulkLoop();
    } finally {
      if (mounted) setState(() => bulkRunning = false);
    }
  }

  Future<void> _bulkLoop() async {
    final seen = <String>{};
    var stale = 0;
    final rnd = Random();
    while (!_stopBulk && bSaved < bTarget) {
      Map<String, dynamic>? list;
      for (var i = 0; i < 45; i++) {
        list = await _readList();
        if (list != null && (list['cards'] as List).isNotEmpty) break;
        _bLog('منتظر لیست خانه‌ها... (تب «مرورگر» باید روی صفحه‌ی لیست جستجو باشه)');
        await Future.delayed(const Duration(seconds: 2));
        if (_stopBulk) return;
      }
      final cards = ((list?['cards'] as List?) ?? []).map((e) => e as Map<String, dynamic>).toList();
      if (cards.isEmpty) {
        _bLog('❌ لیست خانه‌ها پیدا نشد. تو تب «مرورگر» صفحه‌ی نتایج جستجو (نمای لیست) رو باز کن.');
        return;
      }
      bPage = int.tryParse('${list!['page']}') ?? bPage;
      for (final c in cards) {
        if (_stopBulk || bSaved >= bTarget) break;
        final id = c['id'].toString();
        final href = c['href'].toString();
        if (seen.contains(id)) continue;
        seen.add(id);
        if (skipped.contains(href) || history.any((e) => e['source'] == href)) continue;
        setState(() => bChecked++);
        _bLog('بررسی خانه $id ...');
        final r = await _handleHouse(href, maxNew: bTarget - bSaved);
        final res = r['result'];
        if (res == 'saved') {
          setState(() => bSaved += (r['newCount'] as int));
          await _logLink(href, 'favorite');
          await _heart(id, 'click');
          await Future.delayed(const Duration(seconds: 2));
          final st = await _heart(id, 'check');
          if (st != 'full' && st != 'already') {
            _bLog('⚠️ ریلتور ذخیره شد ولی فیوریت نشد (لاگین هستی؟)');
          }
        } else if (res == 'website') {
          setState(() => bWeb++);
          await _addSkip(href);
        } else if (res == 'dup') {
          setState(() => bDup++);
          await _addSkip(href);
        } else {
          setState(() => bFail++);
        }
        await Future.delayed(Duration(seconds: 2 + rnd.nextInt(3)));
      }
      if (_stopBulk || bSaved >= bTarget) break;
      // next page of results
      final again = await _readList();
      if (again == null || again['nextOk'] != true) {
        _bLog('پایان لیست؛ صفحه‌ی بعدی نیست.');
        break;
      }
      _bLog('رفتن به صفحه‌ی بعد...');
      await browser.runJavaScript("document.getElementById('lnkNextResultsPage').click()");
      final firstId = cards.first['id'];
      var changed = false;
      for (var i = 0; i < 20; i++) {
        await Future.delayed(const Duration(milliseconds: 1500));
        final l2 = await _readList();
        final cs = (l2?['cards'] as List?) ?? [];
        if (cs.isNotEmpty && (cs.first as Map)['id'] != firstId) {
          changed = true;
          break;
        }
      }
      if (!changed) {
        stale++;
        if (stale >= 2) {
          _bLog('❌ نتونستم صفحه‌ی بعد رو باز کنم.');
          break;
        }
      } else {
        stale = 0;
      }
    }
    if (bSaved >= bTarget) {
      _bLog('✅ تمام شد: $bSaved ریلتور ذخیره شد.');
    } else if (_stopBulk) {
      _bLog('⏹ متوقف شد: $bSaved از $bTarget ذخیره شد.');
    }
  }

  Future<void> _shareBrowserDebug() async {
    try {
      var h = (await browser.runJavaScriptReturningResult('document.documentElement.outerHTML')).toString();
      if (h.startsWith('"')) h = jsonDecode(h) as String;
      final d = await getTemporaryDirectory();
      final f = File('${d.path}/browser_debug.html');
      await f.writeAsString('<!-- URL: $browserUrl\nLOG:\n${reqLog.join('\n')}\n-->\n$h');
      await Share.shareXFiles([XFile(f.path)]);
    } catch (_) {
      setState(() => status = 'خطا در گرفتن گزارش');
    }
  }

  void _showLog() {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('گزارش مرورگر'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: SelectableText(
                reqLog.isEmpty ? '(خالی)' : reqLog.reversed.join('\n'),
                style: const TextStyle(fontSize: 11),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: _shareBrowserDebug, child: const Text('ارسال گزارش + HTML')),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('بستن')),
        ],
      ),
    );
  }

  Future<File> _file(String n) async =>
      File('${(await getApplicationDocumentsDirectory()).path}/$n');

  Future<void> _loadSettings() async {
    final f = await _file('settings.json');
    if (await f.exists()) {
      final m = jsonDecode(await f.readAsString());
      setState(() => savePath = m['savePath']);
    }
  }

  Future<void> pickFolder() async {
    await Permission.manageExternalStorage.request();
    final p = await FilePicker.platform.getDirectoryPath();
    if (p == null) return;
    await (await _file('settings.json')).writeAsString(jsonEncode({'savePath': p}));
    setState(() {
      savePath = p;
      status = 'پوشه‌ی ذخیره: $p';
    });
  }

  Future<void> _loadHistory() async {
    final f = await _file('history.json');
    if (await f.exists()) {
      final l = jsonDecode(await f.readAsString()) as List;
      setState(() => history = l.cast<Map<String, dynamic>>());
    }
  }

  Future<void> _saveHistory() async =>
      (await _file('history.json')).writeAsString(jsonEncode(history));

  String _idOf(String url) =>
      RegExp(r'/agent/(\d+)').firstMatch(url)?.group(1) ?? url.split('?').first;

  String _safe(String s) {
    final r = s
        .replaceAll(RegExp(r'[\\/:*?"<>|\n\r]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'[. ]+$'), '')
        .trim();
    return r.isEmpty ? 'Unknown' : r;
  }

  Future<Map<String, dynamic>?> _extract() async {
    try {
      final r = await wc.runJavaScriptReturningResult(_js);
      var s = r.toString();
      if (s.startsWith('"')) s = jsonDecode(s) as String;
      return jsonDecode(s) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  String lastError = '';
  String lastDir = '';

  Future<String> _baseDir() async {
    if (savePath != null) return savePath!;
    final ext = await getExternalStorageDirectory();
    return (ext ?? await getApplicationDocumentsDirectory()).path;
  }

  Future<Directory> _dirFor(Map<String, dynamic> e) async =>
      Directory('${await _baseDir()}/${_safe(e['name'].toString())}');

  Future<File?> _findPhoto(Directory d) async {
    for (final x in ['jpg', 'jpeg', 'png', 'webp']) {
      final f = File('${d.path}/photo.$x');
      if (await f.exists()) return f;
    }
    return null;
  }

  // Creates <name>/ with text.txt + photo. Returns true ONLY if both exist.
  // If either is missing the folder is not kept and lastError explains why.
  Future<bool> _writeFiles(Map<String, dynamic> e, {bool webviewFallback = true}) async {
    lastError = '';
    final name = (e['name'] ?? '').toString().trim();
    final infoTxt = (e['info'] ?? '').toString().trim();
    final img = (e['photo'] ?? '').toString();
    if (name.isEmpty) {
      lastError = 'اسم ریلتور خالیه';
      return false;
    }
    if (infoTxt.isEmpty) {
      lastError = 'اطلاعات متنی ریلتور پیدا نشد';
      return false;
    }
    if (img.isEmpty) {
      lastError = 'عکس ریلتور پیدا نشد';
      return false;
    }
    late Directory dir;
    var existed = false;
    try {
      if (savePath != null && !(await Permission.manageExternalStorage.isGranted)) {
        await Permission.manageExternalStorage.request();
      }
      dir = await _dirFor(e);
      lastDir = dir.path;
      existed = await dir.exists();
      await dir.create(recursive: true);
      final text = '$name\r\n${infoTxt.replaceAll('\n', '\r\n')}';
      // UTF-8 with BOM so Windows Notepad shows all characters correctly
      final txt = File('${dir.path}/text.txt');
      await txt.writeAsBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(text)], flush: true);
      if (!await txt.exists() || await txt.length() == 0) {
        throw Exception('text.txt not found after save');
      }
    } catch (err) {
      lastError = err.toString();
      return false;
    }
    final ok = await _downloadPhoto(e, dir, webviewFallback);
    if (!ok) {
      lastError = 'عکس دانلود نشد؛ پوشه ساخته نشد';
      if (!existed) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
      return false;
    }
    return true;
  }

  Future<bool> _downloadPhoto(Map<String, dynamic> e, Directory dir, bool fallback) async {
    final img = (e['photo'] ?? '').toString();
    final uri = Uri.parse((e['url'] ?? 'https://www.realtor.ca').toString()).resolve(img);
    final ext = (RegExp(r'\.(png|webp|jpe?g)(\?|$)', caseSensitive: false)
                .firstMatch(uri.toString())
                ?.group(1) ??
            'jpg')
        .toLowerCase();
    final out = File('${dir.path}/photo.$ext');
    // Attempt 1: direct HTTP download
    try {
      final c = HttpClient();
      final req = await c.getUrl(uri);
      req.headers.set('User-Agent', _ua);
      req.headers.set('Referer', 'https://www.realtor.ca/');
      req.headers.set('Accept', 'image/avif,image/webp,image/*,*/*;q=0.8');
      final res = await req.close();
      if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
      final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      c.close();
      if (bytes.length < 500) throw Exception('small');
      await out.writeAsBytes(bytes);
      return true;
    } catch (_) {}
    if (!fallback) return false;
    // Attempt 2: download inside the WebView (same browser session)
    try {
      _imgWait = Completer<String>();
      await wc.runJavaScript("""
        fetch('${uri.toString()}').then(function(r){return r.blob();}).then(function(b){
          var fr=new FileReader();
          fr.onload=function(){ImgChannel.postMessage(fr.result);};
          fr.readAsDataURL(b);
        }).catch(function(e){ImgChannel.postMessage('ERR:'+e);});
      """);
      final data = await _imgWait!.future.timeout(const Duration(seconds: 25));
      if (data.startsWith('data:')) {
        final bytes = base64Decode(data.split(',').last);
        if (bytes.length > 500) {
          await out.writeAsBytes(bytes);
          return true;
        }
      }
    } catch (_) {}
    // Attempt 3: draw the on-page <img> onto a canvas
    try {
      _imgWait = Completer<String>();
      await wc.runJavaScript("""
        try{
          var im=document.querySelector('img.realtorCardImage');
          var c=document.createElement('canvas');
          c.width=im.naturalWidth;c.height=im.naturalHeight;
          c.getContext('2d').drawImage(im,0,0);
          ImgChannel.postMessage(c.toDataURL('image/jpeg',0.92));
        }catch(e){ImgChannel.postMessage('ERR:'+e);}
      """);
      final data = await _imgWait!.future.timeout(const Duration(seconds: 10));
      if (data.startsWith('data:')) {
        final bytes = base64Decode(data.split(',').last);
        if (bytes.length > 500) {
          await File('${dir.path}/photo.jpg').writeAsBytes(bytes);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<void> process() async {
    final m = RegExp(r'https?://\S+').firstMatch(ctrl.text);
    if (m == null) return setState(() => status = 'لینک معتبر پیدا نشد');
    final url = m.group(0)!;
    final clean = url.split('?').first.split('#').first;
    if (RegExp(r'/real-estate/\d+').hasMatch(clean)) {
      ctrl.clear();
      return _enqueueFav(clean); // a house link: find its agent(s)
    }
    final r = await processUrl(url);
    if (r == 'saved' || r == 'dup') _logLink(clean, 'manual');
    if (r == 'saved') ctrl.clear();
  }

  // returns: 'saved' | 'dup' | 'website' | 'fail'
  Future<String> processUrl(String url, {String? source}) async {
    final id = _idOf(url);
    final dup = history.where((e) => e['id'] == id);
    if (dup.isNotEmpty) {
      setState(() => status = '⚠️ ریلتور تکراری است (${dup.first['name']})');
      return 'dup';
    }
    setState(() {
      busy = true;
      status = 'در حال باز کردن صفحه‌ی ریلتور...';
    });
    await wc.loadRequest(Uri.parse(url));
    Map<String, dynamic>? d;
    var loadSecs = 0;
    for (var i = 0; i < 240; i++) {
      await Future.delayed(const Duration(seconds: 1));
      try {
        await wc.runJavaScript('window.scrollTo(0, document.body.scrollHeight/2)');
      } catch (_) {}
      final r = await _extract();
      if (r == null) continue;
      if (r['blocked'] == true) {
        // Site shows "security verification": wait for the user to pass it
        loadSecs = 0;
        d = null;
        if (!verifying) {
          setState(() {
            verifying = true;
            status =
                '⚠️ سایت تأیید امنیتی خواسته. تو کادر پایین تیک «من ربات نیستم» رو بزن، بعدش خودکار ادامه میده.';
          });
        }
        continue;
      }
      if (verifying) {
        setState(() {
          verifying = false;
          status = 'در حال خواندن اطلاعات...';
        });
      }
      d = r;
      loadSecs++;
      final hasName = (r['name'] ?? '').toString().isNotEmpty;
      final hasPhoto = (r['photo'] ?? '').toString().isNotEmpty;
      final hasInfo = (r['bio'] ?? '').toString().isNotEmpty;
      if (hasName && hasPhoto && ((hasInfo && loadSecs >= 3) || loadSecs >= 8)) break;
      if (loadSecs >= 25) break;
    }
    verifying = false;
    final name = (d?['name'] ?? '').toString();
    if (d == null || name.isEmpty) {
      setState(() {
        busy = false;
        status = '❌ نتونستم اطلاعات ریلتور رو بخونم:\n$url';
      });
      return 'fail';
    }
    if (d['hasWebsite'] == true) {
      setState(() {
        busy = false;
        status = '🌐 $name وبسایت داره؛ ذخیره نشد.';
      });
      return 'website';
    }
    final info = (d['bio'] ?? '').toString();
    final entry = {
      'id': id,
      'url': url,
      'name': name,
      'info': info,
      'photo': d['photo'] ?? '',
      'source': source ?? '',
      'savedAt': DateTime.now().toIso8601String(),
    };
    final ok = await _writeFiles(entry);
    if (!ok) {
      setState(() {
        busy = false;
        status = '❌ $name ذخیره نشد: $lastError';
      });
      return 'fail';
    }
    history.insert(0, entry);
    await _saveHistory();
    setState(() {
      busy = false;
      status = '✅ ذخیره شد: $name\n📁 $lastDir';
    });
    return 'saved';
  }

  // ---------- Excel backup ----------
  Future<void> exportBackup() async {
    final x = Excel.createExcel();
    final sh = x[x.getDefaultSheet()!];
    sh.appendRow(['ID', 'URL', 'Name', 'Information', 'Photo', 'SavedAt', 'Source']
        .map((e) => TextCellValue(e))
        .toList());
    for (final e in history) {
      String c(k) {
        final s = (e[k] ?? '').toString();
        return s.length > 32000 ? s.substring(0, 32000) : s;
      }
      sh.appendRow(['id', 'url', 'name', 'info', 'photo', 'savedAt', 'source']
          .map((k) => TextCellValue(c(k)))
          .toList());
    }
    final ls = x['Links'];
    ls.appendRow(['URL', 'Time', 'Kind'].map((e) => TextCellValue(e)).toList());
    for (final e in linkLog) {
      ls.appendRow(['url', 'time', 'kind'].map((k) => TextCellValue('${e[k] ?? ''}')).toList());
    }
    final bytes = x.encode();
    if (bytes == null) return;
    final d = await getTemporaryDirectory();
    final f = File('${d.path}/realtor_backup.xlsx');
    await f.writeAsBytes(bytes);
    await Share.shareXFiles([XFile(f.path)]);
  }

  Future<void> importBackup() async {
    final r = await FilePicker.platform
        .pickFiles(type: FileType.custom, allowedExtensions: ['xlsx']);
    if (r == null || r.files.single.path == null) return;
    try {
      setState(() {
        busy = true;
        status = 'در حال بازیابی...';
      });
      final x = Excel.decodeBytes(await File(r.files.single.path!).readAsBytes());
      final mainKey = x.tables.keys.firstWhere((k) => k != 'Links');
      final rows = x.tables[mainKey]!.rows;
      var added = 0;
      for (final row in rows.skip(1)) {
        String v(int i) => i < row.length ? (row[i]?.value?.toString() ?? '') : '';
        final Map<String, dynamic> e = {
          'id': v(0),
          'url': v(1),
          'name': v(2),
          'info': v(3),
          'photo': v(4),
          'savedAt': v(5),
          'source': v(6),
        };
        if (e['id'] == '' || history.any((h) => h['id'] == e['id'])) continue;
        history.add(e);
        await _writeFiles(e, webviewFallback: false);
        added++;
      }
      await _saveHistory();
      final lt = x.tables['Links'];
      if (lt != null) {
        for (final row in lt.rows.skip(1)) {
          String v(int i) => i < row.length ? (row[i]?.value?.toString() ?? '') : '';
          if (v(0).isEmpty || linkLog.any((e) => e['url'] == v(0))) continue;
          linkLog.add({'url': v(0), 'time': v(1), 'kind': v(2)});
        }
        await (await _file('links.json')).writeAsString(jsonEncode(linkLog));
      }
      setState(() {
        busy = false;
        status = '✅ $added مورد بازیابی شد';
      });
    } catch (_) {
      setState(() {
        busy = false;
        status = 'فایل اکسل معتبر نیست';
      });
    }
  }

  Future<void> saveDebug() async {
    final m = RegExp(r'https?://\S+').firstMatch(ctrl.text);
    if (m == null) return setState(() => status = 'اول لینک رو بچسبون');
    setState(() {
      busy = true;
      status = 'در حال گرفتن HTML صفحه (حدود ۲۰ ثانیه)...';
    });
    await wc.loadRequest(Uri.parse(m.group(0)!));
    for (var i = 0; i < 20; i++) {
      await Future.delayed(const Duration(seconds: 1));
      try {
        await wc.runJavaScript('window.scrollTo(0, document.body.scrollHeight/2)');
      } catch (_) {}
    }
    try {
      final r = await wc.runJavaScriptReturningResult('document.documentElement.outerHTML');
      var h = r.toString();
      if (h.startsWith('"')) h = jsonDecode(h) as String;
      final ex = await _extract();
      final d = await getTemporaryDirectory();
      final f = File('${d.path}/debug_page.html');
      await f.writeAsString('<!-- EXTRACTED: ${jsonEncode(ex)} -->\n$h');
      setState(() {
        busy = false;
        status = 'فایل آماده شد';
      });
      await Share.shareXFiles([XFile(f.path)]);
    } catch (_) {
      setState(() {
        busy = false;
        status = 'خطا در گرفتن HTML';
      });
    }
  }

  Future<void> openDetail(Map<String, dynamic> e) async {
    final dir = await _dirFor(e);
    final photo = await _findPhoto(dir);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => DetailPage(
          e: e,
          dirPath: dir.path,
          photo: photo,
          onResave: () async {
            final ok = await _writeFiles(e);
            return ok ? '✅ دوباره ذخیره شد: $lastDir' : '❌ $lastError';
          },
        ),
      ),
    );
  }

  Widget _browserTab() => Column(children: [
        Row(children: [
          IconButton(onPressed: () => browser.goBack(), icon: const Icon(Icons.arrow_forward)),
          IconButton(onPressed: () => browser.goForward(), icon: const Icon(Icons.arrow_back)),
          IconButton(onPressed: () => browser.reload(), icon: const Icon(Icons.refresh)),
          Expanded(
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: Text(browserUrl,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
            ),
          ),
          IconButton(onPressed: _showLog, icon: const Icon(Icons.bug_report_outlined)),
        ]),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _manualCapture,
              icon: const Icon(Icons.favorite),
              label: const Text('ذخیره‌ی این صفحه (دستی)'),
            ),
          ),
        ),
        if (status.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
            child: Text(status, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
          ),
        Expanded(child: WebViewWidget(controller: browser)),
      ]);

  Widget _savedTab() => Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          TextField(
            controller: ctrl,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
                border: OutlineInputBorder(), hintText: 'لینک ریلتور یا خانه رو اینجا بچسبون'),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
                onPressed: busy ? null : process,
                child: busy
                    ? const SizedBox(height: 18, width: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('بررسی و ذخیره')),
          ),
          OutlinedButton.icon(
            onPressed: pickFolder,
            icon: const Icon(Icons.folder_open),
            label: Text(savePath == null ? 'انتخاب پوشه‌ی ذخیره' : 'پوشه: $savePath',
                overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(height: 6),
          const Text('ساخت فایل لینک‌ها (تو همون پوشه‌ی ذخیره)', style: TextStyle(fontSize: 12)),
          Row(children: [
            for (final h in [24, 48, 72])
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: OutlinedButton(
                    onPressed: () => exportLinks(h),
                    child: Text('$h ساعت'),
                  ),
                ),
              ),
          ]),
          if (status.isNotEmpty) Padding(padding: const EdgeInsets.all(8), child: Text(status)),
          TextButton(
              onPressed: busy ? null : saveDebug,
              child: const Text('عیب‌یابی: ذخیره و ارسال HTML صفحه')),
          const Divider(),
          Text('تعداد ذخیره‌شده: ${history.length}'),
          Expanded(
            child: ListView(
              children: [
                for (final e in history)
                  ListTile(
                    leading: const Icon(Icons.person),
                    title: Text(e['name'] ?? ''),
                    subtitle: Text((e['savedAt'] ?? '').toString().split('T').first),
                    onTap: () => openDetail(e),
                  )
              ],
            ),
          ),
        ]),
      );

  Widget _autoTab() => ListView(padding: const EdgeInsets.all(16), children: [
        const Text('ذخیره‌ی خودکار ریلتورها', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        const Text(
          'تو تب «مرورگر» اول لاگین کن و صفحه‌ی نتایج جستجو (نمای لیست) رو باز کن. بعد اینجا تعداد ریلتور رو بنویس و شروع رو بزن. '
          'برنامه خونه‌ها رو یکی‌یکی باز می‌کنه، ریلتورهای بدون وبسایت رو ذخیره می‌کنه و خونه‌شون رو فیوریت می‌کنه. '
          'وقتی خونه‌های صفحه تموم شد، میره صفحه‌ی بعد. تا وقتی کار تموم نشده، برنامه رو باز و صفحه رو روشن نگه دار.',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: bulkCtrl,
          keyboardType: TextInputType.number,
          enabled: !bulkRunning,
          decoration: const InputDecoration(
              border: OutlineInputBorder(), labelText: 'تعداد ریلتور برای ذخیره'),
        ),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: (bulkRunning || busy) ? null : startBulk,
              icon: const Icon(Icons.play_arrow),
              label: const Text('شروع'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: bulkRunning ? () => setState(() => _stopBulk = true) : null,
              icon: const Icon(Icons.stop),
              label: const Text('توقف'),
            ),
          ),
        ]),
        const SizedBox(height: 16),
        Text('ذخیره‌شده: $bSaved از $bTarget\n'
            'خانه‌های بررسی‌شده: $bChecked\n'
            'ریلتور دارای وبسایت (رد شد): $bWeb\n'
            'ریلتور تکراری: $bDup\n'
            'ناقص یا ناموفق (بدون عکس/اطلاعات): $bFail\n'
            'صفحه‌ی لیست: $bPage'),
        const SizedBox(height: 8),
        if (bNow.isNotEmpty) Text(bNow),
        if (status.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(status, style: const TextStyle(fontSize: 12))),
      ]);

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) async {
          if (didPop) return;
          if (tab == 0 && await browser.canGoBack()) {
            browser.goBack();
          } else if (tab != 0) {
            setState(() => tab = 0);
          } else {
            SystemNavigator.pop();
          }
        },
        child: Scaffold(
          appBar: AppBar(
            title: Text(tab == 0 ? 'realtor.ca' : (tab == 1 ? 'ذخیره‌ی ریلتور' : 'حالت خودکار')),
            actions: tab == 1
                ? [
                    IconButton(
                        onPressed: busy ? null : exportBackup,
                        icon: const Icon(Icons.upload_file),
                        tooltip: 'Export'),
                    IconButton(
                        onPressed: busy ? null : importBackup,
                        icon: const Icon(Icons.download),
                        tooltip: 'Import'),
                  ]
                : null,
          ),
          body: Stack(children: [
            IndexedStack(index: tab, children: [_browserTab(), _savedTab(), _autoTab()]),
            // extraction panel: tiny when idle, visible while working
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: busy ? (verifying ? 420 : 200) : 1,
              child: Material(
                elevation: busy ? 8 : 0,
                child: Column(children: [
                  if (busy)
                    Container(
                      width: double.infinity,
                      color: Colors.indigo.shade50,
                      padding: const EdgeInsets.all(6),
                      child: Text(status.isEmpty ? 'در حال استخراج...' : status,
                          maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                    ),
                  Expanded(child: WebViewWidget(controller: wc)),
                ]),
              ),
            ),
          ]),
          bottomNavigationBar: NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) => setState(() => tab = i),
            destinations: const [
              NavigationDestination(icon: Icon(Icons.public), label: 'مرورگر'),
              NavigationDestination(icon: Icon(Icons.folder), label: 'ذخیره‌ها'),
              NavigationDestination(icon: Icon(Icons.auto_mode), label: 'خودکار'),
            ],
          ),
        ),
      );
}

class DetailPage extends StatefulWidget {
  final Map<String, dynamic> e;
  final String dirPath;
  final File? photo;
  final Future<String> Function() onResave;
  const DetailPage(
      {super.key,
      required this.e,
      required this.dirPath,
      required this.photo,
      required this.onResave});
  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  String msg = '';
  @override
  Widget build(BuildContext context) {
    final text = '${widget.e['name']}\n${widget.e['info'] ?? ''}';
    final photoUrl = (widget.e['photo'] ?? '').toString();
    return Scaffold(
      appBar: AppBar(title: Text(widget.e['name'] ?? '')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (widget.photo != null)
          Center(child: Image.file(widget.photo!, height: 220))
        else if (photoUrl.isNotEmpty)
          Center(
              child: Image.network(photoUrl,
                  height: 220, errorBuilder: (_, __, ___) => const SizedBox())),
        const SizedBox(height: 16),
        Directionality(
          textDirection: TextDirection.ltr,
          child: SelectableText(text, style: const TextStyle(fontSize: 17, height: 1.6)),
        ),
        const SizedBox(height: 16),
        Text('📁 ${widget.dirPath}', style: const TextStyle(fontSize: 12)),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: text));
                setState(() => msg = 'کپی شد');
              },
              icon: const Icon(Icons.copy),
              label: const Text('کپی'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.icon(
              onPressed: () async {
                setState(() => msg = 'در حال ذخیره...');
                final r = await widget.onResave();
                if (mounted) setState(() => msg = r);
              },
              icon: const Icon(Icons.save),
              label: const Text('ذخیره‌ی دوباره'),
            ),
          ),
        ]),
        if (msg.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 12), child: Text(msg)),
      ]),
    );
  }
}

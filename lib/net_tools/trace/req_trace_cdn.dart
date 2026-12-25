/// 从响应头和 DNS CNAME 推断请求经过的 CDN / 代理层。只是推断：服务端可以
/// 随意改写这些头，回源路径也无法从客户端直接看到。
class CdnLayer {
  const CdnLayer(this.name, {this.pop, this.cache});

  final String name;
  final String? pop;
  final String? cache;

  @override
  String toString() =>
      [name, if (pop != null) pop, if (cache != null) '缓存 $cache'].join(' · ');
}

class CdnInfo {
  const CdnInfo(this.vendor, this.layers, this.evidence, {this.age});

  final String? vendor;
  final List<CdnLayer> layers;
  final List<String> evidence;
  final int? age;

  bool get isEmpty => vendor == null && layers.isEmpty;

  /// 一句话描述，例如「Cloudflare · HKG 香港 · 缓存 HIT」。
  String get summary {
    if (isEmpty) return evidence.isEmpty ? '未识别到 CDN 或代理' : evidence.first;
    final parts = <String>[
      ?vendor,
      for (final l in layers)
        if (l.name != vendor || l.pop != null || l.cache != null)
          [
            if (l.name != vendor) l.name,
            ?l.pop,
            if (l.cache != null) '缓存 ${l.cache}',
          ].join(' '),
      if (age != null && age! > 0) '已缓存 $age 秒',
    ];
    return parts.where((p) => p.isNotEmpty).join(' · ');
  }
}

abstract final class CdnDetector {
  static final _cnameRules = <(RegExp, String)>[
    (RegExp(r'cloudflare\.(net|com)$'), 'Cloudflare'),
    (RegExp(r'cloudfront\.net$'), 'Amazon CloudFront'),
    (RegExp(r'(fastly\.net|fastlylb\.net)$'), 'Fastly'),
    (
      RegExp(r'(akamai(edge|ized|hd)?\.net|edgekey\.net|edgesuite\.net)$'),
      'Akamai',
    ),
    (
      RegExp(
        r'(kunlun\w*\.com|alikunlun\.(com|net)|cdngslb\.com|alicdn\.com|aliyuncs\.com)$',
      ),
      '阿里云 CDN',
    ),
    (
      RegExp(r'(cdn\.dnsv1\.com|cdntip\.com|tcdn\.qq\.com|dnsv1\.com\.cn)$'),
      '腾讯云 CDN',
    ),
    (
      RegExp(
        r'(wscdns\.com|chinanetcenter\.com|wsdvs\.com|lxdns\.com|wsglb0\.com)$',
      ),
      '网宿 CDN',
    ),
    (RegExp(r'(bdydns\.com|jomodns\.com|bcebos\.com)$'), '百度智能云 CDN'),
    (RegExp(r'(volcdns\.com|bytecdn\.cn|volccdn\.com)$'), '火山引擎 CDN'),
    (RegExp(r'(qiniudns\.com|qbox\.me)$'), '七牛云 CDN'),
    (
      RegExp(r'(azureedge\.net|azurefd\.net|trafficmanager\.net)$'),
      'Azure CDN',
    ),
    (RegExp(r'vercel-dns\.com$'), 'Vercel'),
    (RegExp(r'netlify\.(app|com)$'), 'Netlify'),
    (RegExp(r'(googlehosted\.com|ghs\.google\.com|1e100\.net)$'), 'Google'),
    (RegExp(r'b-cdn\.net$'), 'BunnyCDN'),
  ];

  static const _cities = {
    'HKG': '香港',
    'TPE': '台北',
    'MFM': '澳门',
    'NRT': '东京',
    'HND': '东京',
    'KIX': '大阪',
    'ICN': '首尔',
    'SIN': '新加坡',
    'KUL': '吉隆坡',
    'BKK': '曼谷',
    'MNL': '马尼拉',
    'CGK': '雅加达',
    'BOM': '孟买',
    'DEL': '新德里',
    'DXB': '迪拜',
    'PEK': '北京',
    'PKX': '北京',
    'SHA': '上海',
    'PVG': '上海',
    'CAN': '广州',
    'SZX': '深圳',
    'CTU': '成都',
    'HGH': '杭州',
    'XIY': '西安',
    'WUH': '武汉',
    'LAX': '洛杉矶',
    'SJC': '圣何塞',
    'SFO': '旧金山',
    'SEA': '西雅图',
    'PDX': '波特兰',
    'IAD': '华盛顿',
    'DCA': '华盛顿',
    'ORD': '芝加哥',
    'DFW': '达拉斯',
    'ATL': '亚特兰大',
    'MIA': '迈阿密',
    'DEN': '丹佛',
    'PHX': '凤凰城',
    'BOS': '波士顿',
    'JFK': '纽约',
    'EWR': '纽约',
    'LGA': '纽约',
    'YVR': '温哥华',
    'YYZ': '多伦多',
    'GRU': '圣保罗',
    'LHR': '伦敦',
    'LCY': '伦敦',
    'FRA': '法兰克福',
    'AMS': '阿姆斯特丹',
    'CDG': '巴黎',
    'MAD': '马德里',
    'MXP': '米兰',
    'ARN': '斯德哥尔摩',
    'WAW': '华沙',
    'ZRH': '苏黎世',
    'VIE': '维也纳',
    'SYD': '悉尼',
    'MEL': '墨尔本',
    'AKL': '奥克兰',
    'JNB': '约翰内斯堡',
  };

  static String? popLabel(String? code) {
    if (code == null || code.isEmpty) return null;
    final key = code.toUpperCase();
    final city = _cities[key];
    return city == null ? key : '$key $city';
  }

  static CdnInfo detect(
    List<(String, String)> headers, {
    List<String> cnames = const [],
  }) {
    String? h(String name) {
      for (final (k, v) in headers) {
        if (k.toLowerCase() == name) return v;
      }
      return null;
    }

    final evidence = <String>[];
    final layers = <CdnLayer>[];
    String? vendor;
    void found(String name, String why) {
      vendor ??= name;
      evidence.add('$name：$why');
    }

    for (final c in cnames) {
      final host = c.toLowerCase().replaceAll(RegExp(r'\.$'), '');
      for (final (rule, name) in _cnameRules) {
        if (rule.hasMatch(host)) found(name, 'CNAME $host');
      }
    }

    final server = h('server')?.toLowerCase() ?? '';
    final xCache = h('x-cache');
    String? cacheWord(String? v) {
      if (v == null) return null;
      final s = v.toUpperCase();
      for (final w in const [
        'HIT',
        'MISS',
        'EXPIRED',
        'STALE',
        'BYPASS',
        'REVALIDATED',
        'DYNAMIC',
        'REFRESH',
      ]) {
        if (s.contains(w)) return w;
      }
      return null;
    }

    if (h('cf-ray') case final ray?) {
      final pop = ray.split('-').lastOrNull;
      found('Cloudflare', 'CF-Ray $ray');
      layers.add(
        CdnLayer(
          'Cloudflare 边缘',
          pop: popLabel(pop),
          cache: h('cf-cache-status'),
        ),
      );
    } else if (server.contains('cloudflare')) {
      found('Cloudflare', 'Server: $server');
    }
    if (h('x-amz-cf-pop') case final pop?) {
      found('Amazon CloudFront', 'X-Amz-Cf-Pop $pop');
      layers.add(
        CdnLayer(
          'CloudFront 边缘',
          pop: popLabel(RegExp(r'^[A-Za-z]{3}').stringMatch(pop)),
          cache: cacheWord(xCache),
        ),
      );
    }
    if (h('x-served-by') case final served?) {
      final caches = RegExp(
        r'cache-[a-z0-9-]+-([A-Z]{3})\b',
      ).allMatches(served).toList();
      if (caches.isNotEmpty) {
        found('Fastly', 'X-Served-By $served');
        final states = (xCache ?? '').split(',').map((s) => s.trim()).toList();
        // Fastly 的多个节点按「源站侧 → 客户端侧」排列，倒过来展示。
        for (var i = caches.length - 1; i >= 0; i--) {
          layers.add(
            CdnLayer(
              i == caches.length - 1 ? 'Fastly 边缘' : 'Fastly 上层节点',
              pop: popLabel(caches[i].group(1)),
              cache: cacheWord(states.elementAtOrNull(i)),
            ),
          );
        }
      }
    }
    if (server.contains('akamaighost') ||
        h('akamai-cache-status') != null ||
        h('x-akamai-transformed') != null) {
      found(
        'Akamai',
        server.contains('akamai') ? 'Server: $server' : 'Akamai 响应头',
      );
      layers.add(
        CdnLayer(
          'Akamai 边缘',
          cache: cacheWord(h('akamai-cache-status') ?? xCache),
        ),
      );
    }
    if (h('eagleid') != null ||
        h('x-swift-cachetime') != null ||
        (server.contains('tengine') && h('via') != null)) {
      found('阿里云 CDN', h('eagleid') != null ? 'EagleId 响应头' : 'Tengine + Via');
    }
    if (h('x-cache-lookup') case final lookup?) {
      found('腾讯云 CDN', 'X-Cache-Lookup $lookup');
      layers.add(CdnLayer('腾讯云 CDN 节点', cache: cacheWord(lookup)));
    } else if (server.startsWith('nws')) {
      found('腾讯云 CDN', 'Server: $server');
    }
    if (h('x-via') != null &&
        (h('x-ws-request-id') != null ||
            (h('x-via') ?? '').contains('wangsu'))) {
      found('网宿 CDN', 'X-Via 响应头');
    }
    if (h('x-vercel-id') case final id?) {
      final pops = RegExp(
        r'([a-z]{3})\d::',
      ).allMatches(id).map((m) => m.group(1)).toList();
      found('Vercel', 'X-Vercel-Id $id');
      layers.add(
        CdnLayer(
          'Vercel 边缘',
          pop: popLabel(pops.firstOrNull),
          cache: h('x-vercel-cache'),
        ),
      );
    }
    if (h('x-nf-request-id') != null) found('Netlify', 'X-Nf-Request-Id');
    if (h('x-azure-ref') != null) found('Azure Front Door', 'X-Azure-Ref');
    if (server == 'gws' || server == 'esf' || server.contains('google')) {
      found('Google', 'Server: $server');
    }
    if (server.contains('bunnycdn')) {
      found('BunnyCDN', 'Server: $server');
      layers.add(
        CdnLayer(
          'BunnyCDN 边缘',
          pop: h('cdn-requestcountrycode'),
          cache: h('cdn-cache'),
        ),
      );
    }

    // Via 记录了沿途每个代理，按 RFC 9110 从最先经过的开始排列。
    if (h('via') case final via?) {
      final hops = via
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (hops.isNotEmpty) evidence.add('Via：${hops.length} 层代理 · $via');
      if (layers.isEmpty) {
        for (final hop in hops.reversed) {
          final parts = hop.split(RegExp(r'\s+'));
          layers.add(
            CdnLayer(
              '代理 ${parts.elementAtOrNull(1) ?? hop}',
              cache: hop.toUpperCase().contains('HIT') ? 'HIT' : null,
            ),
          );
        }
      }
    }
    if (layers.isEmpty && vendor != null) {
      layers.add(CdnLayer('$vendor 节点', cache: cacheWord(xCache)));
    } else if (layers.isEmpty && xCache != null) {
      evidence.add('X-Cache：$xCache');
      layers.add(CdnLayer('缓存服务器', cache: cacheWord(xCache)));
    }
    final age = int.tryParse(h('age') ?? '');
    return CdnInfo(vendor, layers, evidence, age: age);
  }
}

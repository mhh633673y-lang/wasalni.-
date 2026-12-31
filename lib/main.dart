import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:app_links/app_links.dart';

void main() => runApp(const WasalniApp());

const purple = Color(0xFF8B5CF6);
const bg = Color(0xFF101018);

class WasalniApp extends StatelessWidget {
  const WasalniApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'WASALNI',
    theme: ThemeData.dark().copyWith(
      scaffoldBackgroundColor: const Color(0xFF0B0B14),
      colorScheme: ColorScheme.fromSeed(seedColor: purple, brightness: Brightness.dark),
      appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF0B0B14), elevation: 0),
    ),
    home: const NavigationPage(),
  );
}

class Place {
  final String name;
  final LatLng point;
  Place(this.name, this.point);
}

class NavigationPage extends StatefulWidget {
  const NavigationPage({super.key});
  @override
  State<NavigationPage> createState() => _NavigationPageState();
}

class _NavigationPageState extends State<NavigationPage> {
  final map = MapController();
  final search = TextEditingController();
  final tts = FlutterTts();
  StreamSubscription<Position>? sub;
  StreamSubscription<Uri>? linkSub;
  StreamSubscription<dynamic>? shareSub;
  final AppLinks appLinks = AppLinks();
  LatLng current = const LatLng(33.3152, 44.3661);
  Place? destination;
  List<Place> results = [];
  List<LatLng> route = [];
  double remainingKm = 0, speed = 0;
  int etaMin = 0;
  String lang = 'ar';
  String status = 'جاهز للبحث عن وجهتك';
  bool tracking = false, speaking = true, loading = false;
  DateTime lastReroute = DateTime.fromMillisecondsSinceEpoch(0);

  String tr(String ar, String en, String ku) => lang == 'ar' ? ar : (lang == 'en' ? en : ku);
  String get ttsLocale => lang == 'ar' ? 'ar' : 'en-US';

  @override
  void initState() {
    super.initState();
    tts.setLanguage(ttsLocale);
    tts.setSpeechRate(0.48);
    _locate();
    _initIncomingLinks();
    _initIncomingShares();
  }

  Future<void> _locate() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        setState(() => status = tr('شغّل خدمة الموقع GPS', 'Turn on GPS location', 'GPS چالاک بکە'));
        return;
      }
      var p = await Geolocator.checkPermission();
      if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
      if (p == LocationPermission.denied || p == LocationPermission.deniedForever) {
        setState(() => status = tr('صلاحية الموقع غير متاحة', 'Location permission unavailable', 'مۆڵەتی شوێن نییە'));
        return;
      }
      final pos = await Geolocator.getCurrentPosition();
      setState(() => current = LatLng(pos.latitude, pos.longitude));
      map.move(current, 15);
    } catch (_) {
      setState(() => status = tr('تعذر تحديد الموقع', 'Could not get location', 'شوێن دیاری نەکرا'));
    }
  }


  Future<void> _initIncomingLinks() async {
    linkSub = appLinks.uriLinkStream.listen((uri) {
      _handleIncomingText(uri.toString());
    }, onError: (_) {});
    try {
      final initial = await appLinks.getInitialLink();
      if (initial != null) _handleIncomingText(initial.toString());
    } catch (_) {}
  }

  void _initIncomingShares() {
    shareSub = const EventChannel('com.wasalni.app/share')
        .receiveBroadcastStream()
        .listen((value) {
      if (value is String && value.trim().isNotEmpty) {
        _handleIncomingText(value);
      }
    }, onError: (_) {});
  }

  Future<void> _handleIncomingText(String raw) async {
    var textValue = Uri.decodeComponent(raw.trim());
    final originalUri = Uri.tryParse(textValue);
    if (originalUri != null &&
        (originalUri.scheme == 'http' || originalUri.scheme == 'https')) {
      try {
        final response = await http.get(originalUri).timeout(const Duration(seconds: 8));
        final resolved = response.request?.url.toString();
        if (resolved != null && resolved.isNotEmpty) {
          textValue = '$textValue $resolved';
        }
      } catch (_) {}
    }
    final patterns = <RegExp>[
      RegExp(r'@(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'[?&](?:q|query|destination)=(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'geo:(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'!3d(-?\d{1,2}\.\d+)!4d(-?\d{1,3}\.\d+)'),
      RegExp(r'[?&](?:ll|center|destination)=(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'(-?\d{1,2}\.\d+)\s*,\s*(-?\d{1,3}\.\d+)'),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(textValue);
      if (match != null) {
        final lat = double.tryParse(match.group(1)!);
        final lon = double.tryParse(match.group(2)!);
        if (lat != null && lon != null && lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180) {
          setState(() {
            destination = Place('الموقع المستلم', LatLng(lat, lon));
            search.text = 'الموقع المستلم';
            results = [];
          });
          _buildRoute();
          return;
        }
      }
    }
    final parsed = Uri.tryParse(textValue);
    final query = parsed?.queryParameters['q'] ?? parsed?.queryParameters['query'];
    if (query != null && query.trim().isNotEmpty) {
      search.text = query.trim();
      _searchPlaces();
    } else if (textValue.startsWith('http')) {
      search.text = textValue;
      setState(() => status = 'وصل رابط موقع؛ إذا ما انفتح تلقائياً انسخ إحداثياته والصقها بالبحث.');
    }
  }

  Future<void> _searchPlaces() async {
    final q = search.text.trim();
    if (q.isEmpty) return;
    setState(() { loading = true; status = tr('جاري البحث...', 'Searching...', 'گەڕان...'); });
    try {
      final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
        'q': q, 'format': 'jsonv2', 'limit': '8', 'accept-language': lang == 'ar' ? 'ar' : (lang == 'ku' ? 'ku' : 'en')
      });
      final res = await http.get(uri, headers: {'User-Agent': 'WASALNI-demo/0.4 contact: developer'});
      if (res.statusCode != 200) throw Exception('Search HTTP ${res.statusCode}');
      final data = jsonDecode(res.body) as List;
      results = data.map((e) => Place(
        (e['display_name'] ?? 'Place').toString(),
        LatLng(double.parse(e['lat']), double.parse(e['lon']))
      )).toList();
      setState(() => status = results.isEmpty ? tr('ما لقينا نتائج', 'No results found', 'هیچ ئەنجامێک نەدۆزرایەوە') : tr('اختار وجهتك', 'Choose destination', 'مەبەست هەڵبژێرە'));
    } catch (_) {
      setState(() => status = tr('فشل البحث، جرّب مرة ثانية', 'Search failed, try again', 'گەڕان سەرکەوتوو نەبوو'));
    } finally { setState(() => loading = false); }
  }

  double _distance(LatLng a, LatLng b) => const Distance().as(LengthUnit.Meter, a, b);

  Future<void> _buildRoute({bool announce = true}) async {
    final d = destination;
    if (d == null) return;
    setState(() { loading = true; status = tr('جاري تجهيز الطريق...', 'Building route...', 'ڕێگا ئامادە دەکرێت...'); });
    try {
      final url = Uri.parse('https://router.project-osrm.org/route/v1/driving/${current.longitude},${current.latitude};${d.point.longitude},${d.point.latitude}?overview=full&geometries=geojson');
      final res = await http.get(url);
      if (res.statusCode != 200) throw Exception('Routing HTTP ${res.statusCode}');
      final data = jsonDecode(res.body);
      if (data['code'] != 'Ok' || (data['routes'] as List).isEmpty) throw Exception('No route');
      final r = data['routes'][0];
      final coords = r['geometry']['coordinates'] as List;
      route = coords.map<LatLng>((c) => LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())).toList();
      remainingKm = (r['distance'] as num).toDouble() / 1000;
      etaMin = ((r['duration'] as num).toDouble() / 60).round();
      setState(() => status = tr('تم تحديد الطريق', 'Route ready', 'ڕێگا ئامادەیە'));
      if (announce) _say(tr('تم تحديد الطريق. المسافة ${remainingKm.toStringAsFixed(1)} كيلومتر', 'Route ready. ${remainingKm.toStringAsFixed(1)} kilometers', 'ڕێگا ئامادەیە'));
      if (route.isNotEmpty && mounted) map.fitCamera(CameraFit.coordinates(coordinates: route, padding: const EdgeInsets.all(55)));
      _startTracking();
    } catch (_) {
      setState(() => status = tr('تعذر تحميل الطريق', 'Could not load route', 'نەتوانرا ڕێگا باربکرێت'));
    } finally { setState(() => loading = false); }
  }

  void _startTracking() {
    if (tracking) return;
    tracking = true;
    sub?.cancel();
    sub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 5,
      ),
    ).listen((p) {
      if (!mounted) return;
      final next = LatLng(p.latitude, p.longitude);
      setState(() {
        current = next;
        speed = math.max(0.0, p.speed * 3.6).toDouble();
      });

      if (destination != null && route.isNotEmpty) {
        // Follow the live GPS position while navigation is active.
        map.move(next, map.camera.zoom);
        final progress = _routeProgress(next);
        if (progress.$2 > 100 &&
            DateTime.now().difference(lastReroute).inSeconds > 25) {
          lastReroute = DateTime.now();
          _say(tr(
            'ابتعدت عن الطريق، جاري إعادة الحساب',
            'Off route. Recalculating',
            'لە ڕێگاکە دەرچوویت، ڕێگا نوێ دەکرێتەوە',
          ));
          _buildRoute(announce: false);
        } else {
          setState(() {
            remainingKm = progress.$1 / 1000;
            if (speed > 5) {
              etaMin = (progress.$1 / (speed / 3.6) / 60).round();
            }
          });
        }
      }
    });
  }

  (double, double) _routeProgress(LatLng position) {
    if (route.length < 2) return (_distance(position, destination!.point), double.infinity);
    double nearest = double.infinity;
    int nearestSegment = 0;
    for (int i = 0; i < route.length - 1; i++) {
      final a = route[i], b = route[i + 1];
      final meanLat = (a.latitude + b.latitude + position.latitude) / 3 * math.pi / 180;
      final sx = (b.longitude - a.longitude) * math.cos(meanLat);
      final sy = b.latitude - a.latitude;
      final px = (position.longitude - a.longitude) * math.cos(meanLat);
      final py = position.latitude - a.latitude;
      final denom = sx * sx + sy * sy;
      final t = denom == 0 ? 0.0 : ((px * sx + py * sy) / denom).clamp(0.0, 1.0).toDouble();
      final projected = LatLng(a.latitude + (b.latitude - a.latitude) * t, a.longitude + (b.longitude - a.longitude) * t);
      final d = _distance(position, projected);
      if (d < nearest) { nearest = d; nearestSegment = i; }
    }
    final b = route[nearestSegment + 1];
    double remaining = _distance(position, b);
    for (int i = nearestSegment + 1; i < route.length - 1; i++) {
      remaining += _distance(route[i], route[i + 1]);
    }
    return (remaining, nearest);
  }

  Future<void> _say(String message) async {
    if (!speaking || lang == 'ku') return;
    try { await tts.setLanguage(ttsLocale); await tts.speak(message); } catch (_) {}
  }

  void _chooseLanguage(String? v) {
    if (v == null) return;
    setState(() => lang = v);
    tts.setLanguage(ttsLocale);
  }

  @override
  void dispose() {
    sub?.cancel(); linkSub?.cancel(); shareSub?.cancel(); tts.stop(); search.dispose(); super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFF090812),
    body: SafeArea(child: Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(18, 12, 18, 10), child: Row(children: [
        Container(width: 46, height: 46, decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xFFB45CFF), Color(0xFF6424D8)]),
          borderRadius: BorderRadius.circular(15), boxShadow: [BoxShadow(color: purple.withOpacity(.35), blurRadius: 18, offset: const Offset(0, 5))]),
          child: const Icon(Icons.navigation_rounded, color: Colors.white, size: 27)),
        const SizedBox(width: 12),
        const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('WASALNI', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, letterSpacing: 2.2)),
          Text('دليلك للطريق', style: TextStyle(fontSize: 11, color: Colors.white54)),
        ])),
        _roundAction(Icons.volume_up_rounded, speaking ? Colors.white : Colors.white38, () => setState(() => speaking = !speaking)),
        const SizedBox(width: 8),
        Container(padding: const EdgeInsets.symmetric(horizontal: 8), decoration: BoxDecoration(color: const Color(0xFF211A31), borderRadius: BorderRadius.circular(12), border: Border.all(color: purple.withOpacity(.35))),
          child: DropdownButton<String>(value: lang, underline: const SizedBox(), dropdownColor: const Color(0xFF211A31), style: const TextStyle(color: Colors.white, fontSize: 12),
            items: const [DropdownMenuItem(value: 'ar', child: Text('عربي')), DropdownMenuItem(value: 'en', child: Text('EN')), DropdownMenuItem(value: 'ku', child: Text('کوردی'))], onChanged: _chooseLanguage)),
      ])),
      Padding(padding: const EdgeInsets.fromLTRB(16, 2, 16, 12), child: Container(
        decoration: BoxDecoration(color: const Color(0xFF191624), borderRadius: BorderRadius.circular(18), border: Border.all(color: purple.withOpacity(.32))),
        child: Row(children: [
          const Padding(padding: EdgeInsets.only(left: 14, right: 10), child: Icon(Icons.search_rounded, color: Color(0xFFC18BFF), size: 25)),
          Expanded(child: TextField(controller: search, onSubmitted: (_) => _searchPlaces(), style: const TextStyle(color: Colors.white, fontSize: 14),
            decoration: InputDecoration(hintText: tr('وين تريد تروح؟ ابحث عن مكان', 'Where to? Search a place', 'بۆ کوێ دەچیت؟'), hintStyle: const TextStyle(color: Colors.white38, fontSize: 13), border: InputBorder.none, contentPadding: const EdgeInsets.symmetric(vertical: 17)))),
          IconButton(onPressed: loading ? null : _searchPlaces, icon: const Icon(Icons.arrow_forward_rounded, color: Colors.white),
            style: IconButton.styleFrom(backgroundColor: purple, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)))),
          const SizedBox(width: 7),
        ]))),
      if (results.isNotEmpty) SizedBox(height: 100, child: ListView.builder(scrollDirection: Axis.horizontal, itemCount: results.length,
        itemBuilder: (_, i) => SizedBox(width: 260, child: Card(color: const Color(0xFF211B2D), child: ListTile(
          leading: const Icon(Icons.place_rounded, color: Color(0xFFC18BFF)), title: Text(results[i].name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
          subtitle: Text(tr('اضغط لتحديد الوجهة', 'Tap to choose', 'هەڵبژێرە'), style: const TextStyle(fontSize: 10)),
          onTap: () { setState(() { destination = results[i]; results = []; }); _buildRoute(); },
        ))))),
      Expanded(child: ClipRRect(borderRadius: const BorderRadius.vertical(top: Radius.circular(25)), child: Stack(children: [
        FlutterMap(mapController: map, options: MapOptions(initialCenter: current, initialZoom: 13), children: [
          TileLayer(urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png', userAgentPackageName: 'com.wasalni.app'),
          if (route.isNotEmpty) PolylineLayer(polylines: [Polyline(points: route, color: const Color(0xFF9B5CFF), strokeWidth: 7)]),
          MarkerLayer(markers: [
            Marker(point: current, width: 48, height: 48, child: Container(decoration: BoxDecoration(color: const Color(0xFF251D3A), shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)), child: const Icon(Icons.navigation_rounded, color: Color(0xFF62C8FF), size: 27))),
            if (destination != null) Marker(point: destination!.point, width: 46, height: 46, child: const Icon(Icons.location_pin, color: Color(0xFFFF547A), size: 43)),
          ]),
        ]),
        Positioned(right: 14, top: 14, child: Column(children: [
          _mapButton(Icons.my_location_rounded, _locate), const SizedBox(height: 9),
          _mapButton(Icons.add_rounded, () => map.move(map.camera.center, map.camera.zoom + 1)), const SizedBox(height: 9),
          _mapButton(Icons.remove_rounded, () => map.move(map.camera.center, map.camera.zoom - 1)),
        ])),
        Positioned(left: 14, top: 14, child: Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(color: const Color(0xE91A1426), borderRadius: BorderRadius.circular(13), border: Border.all(color: purple.withOpacity(.45))),
          child: Row(children: [Container(width: 7, height: 7, decoration: const BoxDecoration(color: Color(0xFF53E0A1), shape: BoxShape.circle)), const SizedBox(width: 7),
            Text(tr('GPS متصل', 'GPS READY', 'GPS ئامادەیە'), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700))]))),
      ]))),
      Container(width: double.infinity, padding: const EdgeInsets.fromLTRB(18, 15, 18, 18),
        decoration: const BoxDecoration(color: Color(0xFF15111F), borderRadius: BorderRadius.vertical(top: Radius.circular(25)), boxShadow: [BoxShadow(color: Colors.black45, blurRadius: 22, offset: Offset(0, -5))]),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [Expanded(child: Text(status, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white70, fontSize: 12))),
            if (loading) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFB77AFF)))]),
          const SizedBox(height: 13),
          Row(children: [
            Expanded(child: _metric(tr('السرعة', 'SPEED', 'خێرایی'), '${speed.toStringAsFixed(0)} km/h')),
            Container(width: 1, height: 34, color: Colors.white12),
            Expanded(child: _metric(tr('المسافة', 'DISTANCE', 'دووری'), '${remainingKm.toStringAsFixed(1)} km')),
            Container(width: 1, height: 34, color: Colors.white12),
            Expanded(child: _metric(tr('الوقت', 'ETA', 'کات'), '$etaMin min')),
          ]),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(child: OutlinedButton.icon(onPressed: _locate, icon: const Icon(Icons.my_location_rounded, size: 18), label: Text(tr('موقعي', 'My location', 'شوێنی من')),
              style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: BorderSide(color: purple.withOpacity(.55)), padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))))),
            const SizedBox(width: 10),
            Expanded(flex: 2, child: FilledButton.icon(onPressed: destination == null || loading ? null : () => _buildRoute(), icon: const Icon(Icons.near_me_rounded, size: 19),
              label: Text(tr('ابدأ الملاحة', 'Start navigation', 'دەستپێکردنی ڕێگا')),
              style: FilledButton.styleFrom(backgroundColor: const Color(0xFF873DDB), foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))))),
          ]),
        ])),
    ])),
  );

  Widget _roundAction(IconData icon, Color color, VoidCallback onTap) => Container(
    decoration: BoxDecoration(color: const Color(0xFF211A31), borderRadius: BorderRadius.circular(13)),
    child: IconButton(onPressed: onTap, icon: Icon(icon, color: color)));

  Widget _mapButton(IconData icon, VoidCallback onTap) => Material(
    color: const Color(0xE91A1426), borderRadius: BorderRadius.circular(13),
    child: InkWell(onTap: onTap, borderRadius: BorderRadius.circular(13), child: SizedBox(width: 42, height: 42, child: Icon(icon, color: Colors.white))));

  Widget _metric(String label, String value) => Column(children: [
    Text(label, style: const TextStyle(color: Colors.white60, fontSize: 12)),
    Text(value, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Colors.white)),
  ]);
}

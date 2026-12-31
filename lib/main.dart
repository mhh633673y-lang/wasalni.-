import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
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

  void _handleIncomingText(String raw) {
    final textValue = Uri.decodeComponent(raw.trim());
    final patterns = <RegExp>[
      RegExp(r'@(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'[?&](?:q|query|destination)=(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
      RegExp(r'geo:(-?\d{1,2}\.\d+),\s*(-?\d{1,3}\.\d+)'),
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
    sub = Geolocator.getPositionStream(locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, distanceFilter: 5)).listen((p) {
      final next = LatLng(p.latitude, p.longitude);
      setState(() {
        current = next;
        speed = math.max(0.0, p.speed * 3.6).toDouble();
      });
      if (destination != null && route.isNotEmpty) {
        final progress = _routeProgress(next);
        if (progress.$2 > 100 && DateTime.now().difference(lastReroute).inSeconds > 25) {
          lastReroute = DateTime.now();
          _say(tr('ابتعدت عن الطريق، جاري إعادة الحساب', 'Off route. Recalculating', 'لە ڕێگاکە دەرچوویت، ڕێگا نوێ دەکرێتەوە'));
          _buildRoute(announce: false);
        } else {
          setState(() {
            remainingKm = progress.$1 / 1000;
            if (speed > 5) etaMin = (progress.$1 / (speed / 3.6) / 60).round();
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
    sub?.cancel(); linkSub?.cancel(); tts.stop(); search.dispose(); super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('WASALNI', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 3, fontSize: 22)),
      actions: [
        DropdownButton<String>(value: lang, underline: const SizedBox(), items: const [
          DropdownMenuItem(value: 'ar', child: Text('عربي')),
          DropdownMenuItem(value: 'en', child: Text('English')),
          DropdownMenuItem(value: 'ku', child: Text('کوردی')),
        ], onChanged: _chooseLanguage),
        IconButton(tooltip: tr('الصوت', 'Voice', 'دەنگ'), icon: Icon(speaking ? Icons.volume_up : Icons.volume_off),
          onPressed: () => setState(() => speaking = !speaking)),
      ]),
    body: Column(children: [
      Padding(padding: const EdgeInsets.all(10), child: Row(children: [
        Expanded(child: TextField(controller: search, onSubmitted: (_) => _searchPlaces(),
          decoration: InputDecoration(prefixIcon: const Icon(Icons.search_rounded, color: purple), hintText: tr('وين تريد تروح؟ مكان أو رابط موقع', 'Where to? Place or shared link', 'بۆ کوێ دەچیت؟'),
            filled: true, fillColor: const Color(0xFF20202B), border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none)))),
        const SizedBox(width: 8),
        IconButton.filled(onPressed: loading ? null : _searchPlaces, icon: const Icon(Icons.search), style: IconButton.styleFrom(backgroundColor: purple)),
      ])),
      if (results.isNotEmpty) SizedBox(height: 105, child: ListView.builder(scrollDirection: Axis.horizontal, itemCount: results.length,
        itemBuilder: (_, i) => SizedBox(width: 250, child: Card(color: const Color(0xFF242431), child: ListTile(
          title: Text(results[i].name, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text(tr('اضغط لتحديد الوجهة', 'Tap to set destination', 'کرتە بکە بۆ دیاریکردنی مەبەست')),
          onTap: () { setState(() { destination = results[i]; results = []; }); _buildRoute(); },
        ))))),
      Expanded(child: FlutterMap(mapController: map, options: MapOptions(initialCenter: current, initialZoom: 13),
        children: [
          TileLayer(urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png', userAgentPackageName: 'com.wasalni.app'),
          if (route.isNotEmpty) PolylineLayer(polylines: [Polyline(points: route, color: purple, strokeWidth: 6)]),
          MarkerLayer(markers: [
            Marker(point: current, width: 42, height: 42, child: const Icon(Icons.my_location, color: Colors.lightBlueAccent, size: 34)),
            if (destination != null) Marker(point: destination!.point, width: 42, height: 42, child: const Icon(Icons.location_on, color: Colors.redAccent, size: 38)),
          ]),
        ])),
      Container(width: double.infinity, padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        decoration: const BoxDecoration(color: Color(0xFF1B1B27), borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(status, style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            _metric(tr('السرعة', 'Speed', 'خێرایی'), '${speed.toStringAsFixed(0)} km/h'),
            _metric(tr('المتبقي', 'Remaining', 'ماوە'), '${remainingKm.toStringAsFixed(1)} km'),
            _metric(tr('الوقت', 'ETA', 'کات'), '$etaMin min'),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: OutlinedButton.icon(onPressed: _locate, icon: const Icon(Icons.my_location), label: Text(tr('موقعي', 'My location', 'شوێنی من')))),
            const SizedBox(width: 8),
            Expanded(child: FilledButton.icon(onPressed: destination == null || loading ? null : () => _buildRoute(),
              style: FilledButton.styleFrom(backgroundColor: purple), icon: const Icon(Icons.navigation), label: Text(tr('ابدأ الطريق', 'Start route', 'دەستپێکردنی ڕێگا')))),
          ])
        ])),
    ]),
  );

  Widget _metric(String label, String value) => Column(children: [
    Text(label, style: const TextStyle(color: Colors.white60, fontSize: 12)),
    Text(value, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Colors.white)),
  ]);
}

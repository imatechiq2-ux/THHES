import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:latlong2/latlong.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

final baghdad = tz.getLocation('Asia/Baghdad');
DateTime baghdadNow() => tz.TZDateTime.now(baghdad);
String baghdadDisplay(String value) => tz.TZDateTime.from(DateTime.parse(value), baghdad).toString().substring(0,16);

const apiBase = String.fromEnvironment('ZADFOOD_API', defaultValue: 'https://zadfood-api-production.up.railway.app');
Future<void> main() async { WidgetsFlutterBinding.ensureInitialized(); tzdata.initializeTimeZones(); await Firebase.initializeApp(); await FirebaseMessaging.instance.requestPermission(alert:true,badge:true,sound:true); runApp(const ZadFoodApp()); }

class ZadFoodApp extends StatelessWidget {
  const ZadFoodApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false, title: 'Track Biker',
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff176b4d)),useMaterial3: true),
    home: const LoginPage(),
  );
}

class Api {
  String? token;
  Map<String,dynamic>? user;
  Future<Map<String,dynamic>> request(String method,String path,{Map<String,dynamic>? body}) async {
    final uri=Uri.parse('$apiBase$path');
    final headers={'Content-Type':'application/json',if(token!=null)'Authorization':'Bearer $token'};
    final response=method=='GET'?await http.get(uri,headers:headers):await http.post(uri,headers:headers,body:jsonEncode(body??{}));
    final data=jsonDecode(response.body) as Map<String,dynamic>;
    if(response.statusCode<200||response.statusCode>=300) throw Exception(data['error']??'request_failed');
    return data;
  }
}
final api=Api();

class LoginPage extends StatefulWidget { const LoginPage({super.key}); @override State<LoginPage> createState()=>_LoginPageState(); }
class _LoginPageState extends State<LoginPage>{
  final phone=TextEditingController(),password=TextEditingController(); bool busy=false; String? error;
  Future<void> login() async {setState(()=>{busy=true,error=null});try{
    final d=await api.request('POST','/v1/auth/login',body:{'phone':phone.text.trim(),'password':password.text});
    api.token=d['token'];api.user=Map<String,dynamic>.from(d['user']);
    final role=api.user!['role'];
    if(role!='restaurant'&&role!='biker'&&role!='admin')throw Exception('نوع الحساب غير مدعوم');
    try { final push=await FirebaseMessaging.instance.getToken(); if(push!=null) await api.request('POST','/v1/device-tokens',body:{'token':push,'platform':'android'}); } catch (_) {}
    if(!mounted)return;
    Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>api.user!['role']=='restaurant'?const ManagerPage():api.user!['role']=='admin'?const AdminPage():const BikerPage()));
  }catch(e){setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
  @override Widget build(BuildContext context)=>Scaffold(body:Center(child:SingleChildScrollView(padding:const EdgeInsets.all(24),child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:420),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
    const Icon(Icons.delivery_dining,size:70,color:Color(0xff176b4d)),const SizedBox(height:12),const Text('Track Biker',textAlign:TextAlign.center,style:TextStyle(fontSize:30,fontWeight:FontWeight.bold)),const Text('إدارة المطعم وتتبع السائقين',textAlign:TextAlign.center),const SizedBox(height:28),
    TextField(controller:phone,keyboardType:TextInputType.phone,decoration:const InputDecoration(labelText:'رقم الهاتف',border:OutlineInputBorder())),const SizedBox(height:12),
    TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور',border:OutlineInputBorder())),
    if(error!=null)Padding(padding:const EdgeInsets.only(top:12),child:Text(error!,style:const TextStyle(color:Colors.red))),
    const SizedBox(height:20),FilledButton(onPressed:busy?null:login,child:Text(busy?'جارٍ الدخول...':'تسجيل الدخول')),
  ])))));
}


class AdminPage extends StatefulWidget {const AdminPage({super.key});@override State<AdminPage> createState()=>_AdminPageState();}
class _AdminPageState extends State<AdminPage>{
  List<Map<String,dynamic>> restaurants=[];String? selected;String? error;bool busy=false;
  final name=TextEditingController(),phone=TextEditingController(),password=TextEditingController();
  @override void initState(){super.initState();load();}
  Future<void> load()async{try{final d=await api.request('GET','/v1/admin/restaurants');if(mounted)setState(()=>restaurants=List<Map<String,dynamic>>.from(d['restaurants']));}catch(e){if(mounted)setState(()=>error=e.toString());}}
  Future<void> create()async{if(selected==null){setState(()=>error='اختر المطعم أولاً');return;}setState(()=>{busy=true,error=null});try{final d=await api.request('POST','/v1/admin/restaurants/$selected/manager',body:{'fullName':name.text.trim(),'phone':phone.text.trim(),'password':password.text});if(mounted){setState(()=>error='تم إنشاء حساب المدير: ${d['manager']['phone_e164']}');name.clear();phone.clear();password.clear();}}catch(e){if(mounted)setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('إدارة زاد فود')),body:ListView(padding:const EdgeInsets.all(18),children:[
    const Text('إنشاء حساب صاحب مطعم',style:TextStyle(fontSize:22,fontWeight:FontWeight.bold)),
    const SizedBox(height:14),
    DropdownButtonFormField<String>(value:selected,decoration:const InputDecoration(labelText:'المطعم',border:OutlineInputBorder()),items:restaurants.map((r)=>DropdownMenuItem(value:r['id'].toString(),child:Text(r['name']))).toList(),onChanged:(v)=>setState(()=>selected=v)),
    const SizedBox(height:12),TextField(controller:name,decoration:const InputDecoration(labelText:'اسم صاحب المطعم',border:OutlineInputBorder())),
    const SizedBox(height:12),TextField(controller:phone,keyboardType:TextInputType.phone,decoration:const InputDecoration(labelText:'رقم الهاتف / اسم الدخول',border:OutlineInputBorder())),
    const SizedBox(height:12),TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور (12 حرفاً على الأقل)',border:OutlineInputBorder())),
    if(error!=null)Padding(padding:const EdgeInsets.all(10),child:Text(error!,style:const TextStyle(color:Colors.red))),
    const SizedBox(height:14),FilledButton(onPressed:busy?null:create,child:Text(busy?'جارٍ الإنشاء...':'إنشاء حساب المدير')),
    const Divider(height:32),const Text('المطاعم المسجلة',style:TextStyle(fontWeight:FontWeight.bold,fontSize:18)),
    ...restaurants.map((r)=>ListTile(leading:const Icon(Icons.storefront),title:Text(r['name']),subtitle:Text(r['owner_user_id']==null?'لا يوجد مدير معيّن':'يوجد حساب مدير'))),
  ]));
}

class ManagerPage extends StatefulWidget {const ManagerPage({super.key});@override State<ManagerPage> createState()=>_ManagerPageState();}
class _ManagerPageState extends State<ManagerPage>{
  List<Map<String,dynamic>> locations=[];List<Map<String,dynamic>> requests=[];List<Map<String,dynamic>> bikers=[];List<Map<String,dynamic>> shifts=[];Timer? timer;io.Socket? socket;String? error;
  @override void initState(){super.initState();load();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('biker:location',(_)=>load());socket!.on('shift:end_request',(_)=>load());timer=Timer.periodic(const Duration(seconds:15),(_)=>load());}
  Future<void> load()async{try{final a=await api.request('GET','/v1/restaurant/live-locations');final b=await api.request('GET','/v1/restaurant/shift-end-requests');final c=await api.request('GET','/v1/restaurant/bikers');final d=await api.request('GET','/v1/restaurant/shifts');if(mounted)setState(()=>{locations=List<Map<String,dynamic>>.from(a['locations']),requests=List<Map<String,dynamic>>.from(b['requests']),bikers=List<Map<String,dynamic>>.from(c['bikers']),shifts=List<Map<String,dynamic>>.from(d['shifts']),error=null});}catch(e){if(mounted)setState(()=>error=e.toString());}}

  Future<void> addBiker()async{
    final name=TextEditingController(),phone=TextEditingController(),password=TextEditingController();
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('إضافة سائق'),content:Column(mainAxisSize:MainAxisSize.min,children:[
      TextField(controller:name,decoration:const InputDecoration(labelText:'اسم السائق')),
      TextField(controller:phone,keyboardType:TextInputType.phone,decoration:const InputDecoration(labelText:'رقم الهاتف')),
      TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة مرور مؤقتة')),
    ]),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('إنشاء الحساب'))]));
    if(ok==true){try{await api.request('POST','/v1/restaurant/bikers',body:{'fullName':name.text,'phone':phone.text,'password':password.text,'vehicleType':'motorcycle'});await load();}catch(e){setState(()=>error=e.toString());}}
  }
  Future<void> addShift()async{
    if(bikers.isEmpty){setState(()=>error='أضف سائقاً أولاً');return;}
    String bikerId=bikers.first['id'].toString();
    DateTime start=baghdadNow().add(const Duration(hours:1)),end=baghdadNow().add(const Duration(hours:13));
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(title:const Text('جدولة شفت'),content:Column(mainAxisSize:MainAxisSize.min,children:[
      DropdownButtonFormField<String>(value:bikerId,decoration:const InputDecoration(labelText:'السائق'),items:bikers.map((b)=>DropdownMenuItem(value:b['id'].toString(),child:Text(b['full_name']))).toList(),onChanged:(v)=>refresh(()=>bikerId=v??bikerId)),
      ListTile(title:const Text('بداية الشفت'),subtitle:Text(start.toString().substring(0,16)),onTap:()async{final d=await showDatePicker(context:ctx,initialDate:start,firstDate:DateTime.now().subtract(const Duration(days:1)),lastDate:DateTime.now().add(const Duration(days:365)));if(d!=null){final t=await showTimePicker(context:ctx,initialTime:TimeOfDay.fromDateTime(start));if(t!=null)refresh(()=>start=DateTime(d.year,d.month,d.day,t.hour,t.minute));}}),
      ListTile(title:const Text('نهاية الشفت'),subtitle:Text(end.toString().substring(0,16)),onTap:()async{final d=await showDatePicker(context:ctx,initialDate:end,firstDate:DateTime.now().subtract(const Duration(days:1)),lastDate:DateTime.now().add(const Duration(days:365)));if(d!=null){final t=await showTimePicker(context:ctx,initialTime:TimeOfDay.fromDateTime(end));if(t!=null)refresh(()=>end=DateTime(d.year,d.month,d.day,t.hour,t.minute));}}),
      const Text('يُحسب الوقت حسب توقيت بغداد على جهازك.'),
    ]),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ الشفت'))])));
    if(ok==true){try{await api.request('POST','/v1/restaurant/shifts',body:{'bikerUserId':bikerId,'startsAt':tz.TZDateTime(baghdad,start.year,start.month,start.day,start.hour,start.minute).toUtc().toIso8601String(),'endsAt':tz.TZDateTime(baghdad,end.year,end.month,end.day,end.hour,end.minute).toUtc().toIso8601String()});await load();}catch(e){setState(()=>error=e.toString());}}
  }
  Future<void> decide(String id,bool approve)async{try{await api.request('POST','/v1/restaurant/shift-end-requests/$id/decision',body:{'decision':approve?'approve':'reject'});await load();}catch(e){setState(()=>error=e.toString());}}
  @override void dispose(){timer?.cancel();socket?.dispose();super.dispose();}
  @override Widget build(BuildContext context){final points=locations.where((x)=>x['latitude']!=null&&x['longitude']!=null).toList();return Scaffold(appBar:AppBar(title:const Text('لوحة صاحب المطعم'),actions:[IconButton(onPressed:addBiker,tooltip:'إضافة سائق',icon:const Icon(Icons.person_add_alt_1)),IconButton(onPressed:addShift,tooltip:'جدولة شفت',icon:const Icon(Icons.add_alarm))]),body:Column(children:[
    if(error!=null)Text(error!,style:const TextStyle(color:Colors.red)),
    Expanded(flex:3,child:FlutterMap(options:MapOptions(initialCenter:const LatLng(33.3152,44.3661),initialZoom:11),children:[
      TileLayer(urlTemplate:'https://tile.openstreetmap.org/{z}/{x}/{y}.png',userAgentPackageName:'com.zadfood.managerbiker'),
      MarkerLayer(markers:points.map((p)=>Marker(point:LatLng(double.parse(p['latitude'].toString()),double.parse(p['longitude'].toString())),width:130,height:55,child:Column(children:[const Icon(Icons.motorcycle,color:Colors.red,size:28),Container(color:Colors.white,padding:const EdgeInsets.all(3),child:Text('${p['biker_name']}'))]))).toList()),
    ])),
    Expanded(flex:2,child:ListView(children:[
      const ListTile(title:Text('السائقون المباشرون',style:TextStyle(fontWeight:FontWeight.bold))),
      ...points.map((p)=>ListTile(leading:const Icon(Icons.delivery_dining),title:Text('${p['biker_name']}'),subtitle:Text('${p['movement_state']=='stopped'?'متوقف':'يتحرك'} • ${p['speed_kmh']??'—'} كم/س'),trailing:Text(p['recorded_at'].toString().substring(11,16)))),
      ...shifts.take(12).map((sh)=>ListTile(leading:const Icon(Icons.schedule),title:Text(sh['biker_name']??'سائق'),subtitle:Text('${baghdadDisplay(sh['scheduled_start'])} — ${baghdadDisplay(sh['scheduled_end'])}'),trailing:Text(sh['status']))),const Divider(),const ListTile(title:Text('طلبات إنهاء الشفت',style:TextStyle(fontWeight:FontWeight.bold))),
      ...requests.map((r)=>ListTile(title:Text(r['biker_name']??'سائق'),subtitle:Text(r['biker_note']??'طلب إنهاء الشفت'),trailing:Wrap(children:[IconButton(onPressed:()=>decide(r['id'],true),icon:const Icon(Icons.check,color:Colors.green)),IconButton(onPressed:()=>decide(r['id'],false),icon:const Icon(Icons.close,color:Colors.red))]))),
    ])),
  ]));}
}

class BikerPage extends StatefulWidget {const BikerPage({super.key});@override State<BikerPage> createState()=>_BikerPageState();}
class _BikerPageState extends State<BikerPage>{
  Map<String,dynamic>? shift;StreamSubscription<Position>? gps;io.Socket? socket;String message='';bool busy=false;
  @override void initState(){super.initState();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('shift:end_decision',(data){if(data is Map&&data['decision']=='approved'){gps?.cancel();}loadShift();});socket!.on('shift:due',(_)=>loadShift());socket!.on('shift:expired',(_){gps?.cancel();gps=null;loadShift();});loadShift();}
  Future<void> loadShift()async{try{final d=await api.request('GET','/v1/biker/shift');if(mounted)setState(()=>shift=d['shift']);if(d['shift']!=null&&['active','end_requested'].contains(d['shift']['status'])&&gps==null){await beginGps();}}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> start()async{if(shift==null)return;try{await api.request('POST','/v1/biker/shifts/${shift!['id']}/start');await loadShift();}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> beginGps()async{
    if(!await Geolocator.isLocationServiceEnabled()){
      if(mounted)setState(()=>message='فعّل خدمة الموقع GPS أولاً.');
      await Geolocator.openLocationSettings();
      return;
    }
    var permission=await Geolocator.checkPermission();
    if(permission==LocationPermission.denied)permission=await Geolocator.requestPermission();
    if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever){
      if(mounted)setState(()=>message='يجب السماح بالوصول إلى الموقع لتفعيل التتبع.');
      await Geolocator.openAppSettings();
      return;
    }
    if(permission!=LocationPermission.always){
      if(mounted)setState(()=>message='للتتبع عند إغلاق الشاشة، افتح إعدادات التطبيق واختر الموقع: السماح طوال الوقت، ثم ارجع واضغط إعادة تفعيل GPS.');
      await Geolocator.openAppSettings();
      return;
    }
    gps?.cancel();
    final LocationSettings settings=defaultTargetPlatform==TargetPlatform.android
      ? AndroidSettings(
          accuracy:LocationAccuracy.high,
          distanceFilter:0,
          intervalDuration:const Duration(seconds:10),
          foregroundNotificationConfig:const ForegroundNotificationConfig(
            notificationTitle:'Track Biker - تتبع الشفت',
            notificationText:'موقعك يُشارك مع مدير مطعمك أثناء الشفت.',
            notificationChannelName:'تتبع السائقين',
            enableWakeLock:true,
            setOngoing:true,
          ),
        )
      : const LocationSettings(accuracy:LocationAccuracy.high,distanceFilter:0);
    gps=Geolocator.getPositionStream(locationSettings:settings).listen((p)async{
      try{
        await api.request('POST','/v1/biker/location',body:{
          'latitude':p.latitude,'longitude':p.longitude,
          'speedKmh':(p.speed*3.6).clamp(0,300),
          'heading':p.heading,'accuracyM':p.accuracy
        });
      }catch(_){}
    },onError:(e){if(mounted)setState(()=>message='تعذر قراءة GPS: $e');});
    if(mounted)setState(()=>message='التتبع المباشر يعمل.');
  }
  Future<void> requestEnd()async{if(shift==null)return;setState(()=>busy=true);try{await api.request('POST','/v1/biker/shifts/${shift!['id']}/end-request',body:{});setState(()=>message='تم إرسال طلب إنهاء الشفت، انتظر موافقة المدير.');await loadShift();}catch(e){setState(()=>message=e.toString());}finally{setState(()=>busy=false);}}
  @override void dispose(){gps?.cancel();socket?.dispose();super.dispose();}
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('شفت السائق')),body:Center(child:Padding(padding:const EdgeInsets.all(24),child:shift==null?Text(message.isEmpty?'لا يوجد شفت حالي.':message):Column(mainAxisSize:MainAxisSize.min,children:[
    const Icon(Icons.schedule,size:64,color:Color(0xff176b4d)),Text(shift!['restaurant_name']??'مطعمي',style:const TextStyle(fontSize:22,fontWeight:FontWeight.bold)),
    Text('من ${baghdadDisplay(shift!['scheduled_start'])} إلى ${baghdadDisplay(shift!['scheduled_end'])}',textAlign:TextAlign.center),const SizedBox(height:20),
    Text('الحالة: ${shift!['status']}'),if(message.isNotEmpty)Text(message),
    const SizedBox(height:18),
    if(shift!['status']=='awaiting_start')FilledButton(onPressed:start,child:const Text('بدء الشفت والتتبع')),
    if(shift!['status']=='scheduled')const Text('ينتظر موعد بداية الشفت'),
    if(shift!['status']=='active')FilledButton(onPressed:busy?null:requestEnd,child:const Text('طلب إنهاء الشفت')),
    if(shift!['status']=='active')OutlinedButton(onPressed:beginGps,child:const Text('إعادة تفعيل GPS')),
    if(shift!['status']=='end_requested')const Text('طلبك بانتظار موافقة المدير'),
  ]))));
}

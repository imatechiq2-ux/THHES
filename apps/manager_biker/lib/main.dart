import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as maplibre;
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'driver_navigation_page.dart';
import 'track_maps_prototype_page.dart';
import 'track_manager_updates.dart';
import 'dashboard_page.dart';

final baghdad = tz.getLocation('Asia/Baghdad');
DateTime baghdadNow() => tz.TZDateTime.now(baghdad);
String baghdadDisplay(String value) => tz.TZDateTime.from(DateTime.parse(value), baghdad).toString().substring(0,16);

const apiBase = String.fromEnvironment('TRACK_BIKER_API', defaultValue: 'https://zadfood-api-production.up.railway.app');
const mapboxAccessToken = String.fromEnvironment('MAPBOX_ACCESS_TOKEN');
const appMode = String.fromEnvironment('APP_MODE', defaultValue: 'all');
const secureStore = FlutterSecureStorage();
final ValueNotifier<ThemeMode> appThemeMode=ValueNotifier(ThemeMode.light);
final ValueNotifier<Locale> appLocale=ValueNotifier(const Locale('ar'));
bool get isEnglish=>appLocale.value.languageCode=='en';


String _driverTimeAgo(DateTime time) {
  final elapsed = DateTime.now().difference(time.toLocal());
  if (elapsed.inMinutes < 1) return 'الآن';
  if (elapsed.inMinutes < 60) return 'منذ ${elapsed.inMinutes} د';
  if (elapsed.inHours < 24) return 'منذ ${elapsed.inHours} س';
  return time.toLocal().toString().substring(0, 16);
}

class DriverCard extends StatelessWidget {
  final Driver driver;
  final ValueChanged<String> onSendAlert;
  final Widget? actions;

  const DriverCard({
    super.key,
    required this.driver,
    required this.onSendAlert,
    this.actions,
  });

  static const quickMessages = ['تأخرت', 'تحرك', 'ارجع للمطعم'];

  @override
  Widget build(BuildContext context) {
    final (label, color, icon) = switch (driver.status) {
      DriverStatus.online => ('متصل', Colors.green, Icons.wifi),
      DriverStatus.gpsOff => ('GPS متوقف', Colors.red, Icons.gps_off),
      DriverStatus.offline => ('لا يوجد اتصال', Colors.red, Icons.wifi_off),
      DriverStatus.offShift => ('خارج الشفت', Colors.grey, Icons.bedtime),
    };
    final speed = driver.status == DriverStatus.online
        ? '${driver.speed.round()} كم/س'
        : 'السرعة غير معروفة';

    return Card(
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(driver.name),
        subtitle: Text('$label · $speed\n${driver.lastUpdate == null ? 'لا يوجد تحديث' : 'آخر تحديث ${_driverTimeAgo(driver.lastUpdate!)}'}'),
        isThreeLine: true,
        trailing: Wrap(
          spacing: 0,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (driver.phone.isNotEmpty)
              IconButton(
                tooltip: 'اتصال',
                icon: const Icon(Icons.call),
                onPressed: () async {
                  final uri = Uri(scheme: 'tel', path: driver.phone);
                  if (!await launchUrl(uri)) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('تعذر فتح تطبيق الاتصال')),
                      );
                    }
                  }
                },
              ),
            PopupMenuButton<String>(
              tooltip: 'إرسال تنبيه',
              icon: const Icon(Icons.notifications_active),
              onSelected: onSendAlert,
              itemBuilder: (_) => [
                for (final message in quickMessages)
                  PopupMenuItem(value: message, child: Text(message)),
              ],
            ),
            if (actions != null) actions!,
          ],
        ),
      ),
    );
  }
}


class MotionStatusView {
  final String code;
  final String label;
  final IconData icon;
  final Color color;
  const MotionStatusView(this.code,this.label,this.icon,this.color);
}

double? readSpeedKmh(dynamic value) {
  if (value is num) return value.toDouble();
  return double.tryParse(value?.toString() ?? '');
}

bool isLocationStale(dynamic recordedAt) {
  final raw = recordedAt?.toString() ?? '';
  if (raw.isEmpty) return true;
  try {
    final parsed = DateTime.parse(raw);
    return DateTime.now().difference(parsed.toLocal()).inSeconds > 75;
  } on FormatException {
    return true;
  }
}

MotionStatusView motionStatusFor({
  String? state,
  double? speedKmh,
  bool stale = false,
}) {
  if (stale) return const MotionStatusView('stale','بيانات الموقع قديمة',Icons.signal_wifi_connected_no_internet_4_rounded,Color(0xff78909c));
  switch (state) {
    case 'stopped':
      return const MotionStatusView('stopped','متوقف',Icons.pause_circle_filled_rounded,Color(0xffe05252));
    case 'congested':
      return const MotionStatusView('congested','ازدحام محتمل',Icons.traffic_rounded,Color(0xffef8f27));
    case 'slow':
      return const MotionStatusView('slow','حركة بطيئة',Icons.slow_motion_video_rounded,Color(0xffe0ad22));
    case 'moving':
      return const MotionStatusView('moving','يتحرك',Icons.navigation_rounded,Color(0xff20a56b));
  }
  if (speedKmh == null) return const MotionStatusView('unknown','بانتظار GPS',Icons.gps_not_fixed_rounded,Color(0xff78909c));
  if (speedKmh < 2.5) return const MotionStatusView('stopped','متوقف',Icons.pause_circle_filled_rounded,Color(0xffe05252));
  if (speedKmh < 12) return const MotionStatusView('slow','حركة بطيئة',Icons.slow_motion_video_rounded,Color(0xffe0ad22));
  return const MotionStatusView('moving','يتحرك',Icons.navigation_rounded,Color(0xff20a56b));
}

final localAuth = LocalAuthentication();
final localNotifications = FlutterLocalNotificationsPlugin();
const alertChannel = AndroidNotificationChannel('track_alerts','تنبيهات Track',description:'تنبيهات الشفت والسلامة والمحادثات',importance:Importance.max,playSound:true);
const driverWarningChannel = AndroidNotificationChannel('track_driver_warnings_v1','تحذيرات المدير للسائق',description:'تنبيهات عاجلة بصوت للسائق عند إرسال تحذير من إدارة المطعم',importance:Importance.max,playSound:true,enableVibration:true);
final ValueNotifier<Map<String,String>?> driverWarningBanner = ValueNotifier(null);
Timer? _driverWarningHideTimer;
Timer? _driverWarningSoundTimer;

final ValueNotifier<String?> _diagnosticLastError = ValueNotifier<String?>(null);

String _diagnosticErrorText(Object error, StackTrace? stackTrace) {
  final lines = (stackTrace?.toString() ?? 'Stack trace unavailable')
      .split('\n')
      .take(15)
      .join('\n');
  return '${error.runtimeType}: $error\n\nFirst 15 stack trace lines:\n$lines';
}

void _recordDiagnosticError(Object error, StackTrace? stackTrace) {
  final report = _diagnosticErrorText(error, stackTrace);
  _diagnosticLastError.value = report;
  debugPrint('TRACK_DIAGNOSTIC_ERROR\\n$report');
}

class DiagnosticErrorScreen extends StatelessWidget {
  final String errorText;
  const DiagnosticErrorScreen({super.key, required this.errorText});

  @override
  Widget build(BuildContext context) => Material(
    color: const Color(0xffeeeeee),
    child: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Icon(Icons.error_outline, color: Colors.red, size: 48),
            const SizedBox(height: 10),
            const Text('حدث خطأ داخل Track Manager',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Expanded(
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  border: Border.all(color: Colors.red.shade200),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(errorText,
                    style: const TextStyle(fontSize: 12, color: Colors.black87)),
                ),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () => Clipboard.setData(ClipboardData(text: errorText)),
              icon: const Icon(Icons.copy),
              label: const Text('نسخ رسالة الخطأ'),
            ),
            OutlinedButton.icon(
              onPressed: () {
                _diagnosticLastError.value = null;
                runApp(const TrackApp());
              },
              icon: const Icon(Icons.refresh),
              label: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      ),
    ),
  );
}

void _installDiagnosticErrorHandlers() {
  ErrorWidget.builder = (details) {
    final report = _diagnosticErrorText(details.exception, details.stack);
    _diagnosticLastError.value = report;
    return DiagnosticErrorScreen(errorText: report);
  };
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    _recordDiagnosticError(details.exception, details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    _recordDiagnosticError(error, stackTrace);
    return true;
  };
}

String? _lastDriverWarningId;
void showDriverWarningBanner({required String title,required String body,String? id}) {
 if (id != null && id == _lastDriverWarningId) return;
 _lastDriverWarningId = id;
 _driverWarningHideTimer?.cancel();
 _driverWarningSoundTimer?.cancel();
 driverWarningBanner.value = {'title':title,'body':body};
 SystemSound.play(SystemSoundType.alert);
 _driverWarningSoundTimer = Timer.periodic(const Duration(milliseconds:1100), (_) {
  if (driverWarningBanner.value != null) SystemSound.play(SystemSoundType.alert);
 });
 _driverWarningHideTimer = Timer(const Duration(seconds:12), () {
  driverWarningBanner.value = null;
  _driverWarningSoundTimer?.cancel();
  _driverWarningSoundTimer = null;
 });
}
Future<void> main() async {
 WidgetsFlutterBinding.ensureInitialized();
 _installDiagnosticErrorHandlers();
 tzdata.initializeTimeZones();

 // Show the application immediately. Optional platform services must not
 // prevent the first Flutter frame from being rendered.
 runApp(const TrackApp());
 unawaited(_initializeAppServices());
}

Future<void> _initializeAppServices() async {
 try {
  final savedTheme = await secureStore.read(key:'track_theme_mode');
  appThemeMode.value = savedTheme == 'dark' ? ThemeMode.dark : ThemeMode.light;
 } catch (error) {
  debugPrint('Track theme preference unavailable: $error');
 }
 try {
  final savedLocale = await secureStore.read(key:'track_locale');
  appLocale.value = savedLocale == 'en' ? const Locale('en') : const Locale('ar');
 } catch (error) {
  debugPrint('Track locale preference unavailable: $error');
 }

 try {
  await Firebase.initializeApp();
  await FirebaseMessaging.instance.requestPermission(alert:true,badge:true,sound:true);
  await localNotifications.initialize(const InitializationSettings(android:AndroidInitializationSettings('@mipmap/ic_launcher')));
  final androidNotifications=localNotifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  await androidNotifications?.createNotificationChannel(alertChannel);
  await androidNotifications?.createNotificationChannel(driverWarningChannel);
  FirebaseMessaging.onMessage.listen((message){
   final title=message.notification?.title??'تحذير من إدارة المطعم';
   final body=message.notification?.body??'لديك تحذير جديد';
   if(message.data['type']=='biker_alert'){
    showDriverWarningBanner(title:title,body:body,id:message.data['alertId']);
    return;
   }
   localNotifications.show(message.hashCode,title,body,NotificationDetails(android:AndroidNotificationDetails(alertChannel.id,alertChannel.name,channelDescription:alertChannel.description,importance:Importance.max,priority:Priority.high,playSound:true)));
  });
 } catch (error, stackTrace) {
  // Firebase or notification setup may fail on a device; keep the app usable.
  debugPrint('Track push/notification initialization failed: $error');
  debugPrintStack(stackTrace:stackTrace);
 }
}

class TrackApp extends StatelessWidget {
  const TrackApp({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
    valueListenable:appThemeMode,
    builder:(context,mode,_)=>ValueListenableBuilder<Locale>(
      valueListenable:appLocale,
      builder:(context,locale,_)=>MaterialApp(
        debugShowCheckedModeBanner:false,
        title:appMode=='driver'?'Track Biker':'Track Manager',
        locale:locale,
        supportedLocales:const [Locale('ar'),Locale('en')],
        localizationsDelegates:GlobalMaterialLocalizations.delegates,
        themeMode:mode,
        theme:ThemeData(
          useMaterial3:true,brightness:Brightness.light,
          scaffoldBackgroundColor:appMode=='driver'?const Color(0xfffff8f3):const Color(0xfff2f6fc),
          colorScheme:ColorScheme.fromSeed(seedColor:appMode=='driver'?const Color(0xff0d3b2e):const Color(0xff0879df),brightness:Brightness.light,surface:Colors.white),
          appBarTheme:AppBarTheme(backgroundColor:appMode=='driver'?const Color(0xff0b3529):const Color(0xff082d63),foregroundColor:Colors.white,elevation:0,centerTitle:false,titleTextStyle:const TextStyle(fontSize:18,fontWeight:FontWeight.w800,color:Colors.white)),
          cardTheme:CardThemeData(color:Colors.white,elevation:1,shadowColor:const Color(0x160b2545),margin:const EdgeInsets.symmetric(vertical:6,horizontal:2),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18),side:const BorderSide(color:Color(0xffe7edf3)))),
          inputDecorationTheme:InputDecorationTheme(filled:true,fillColor:Colors.white,contentPadding:const EdgeInsets.symmetric(horizontal:16,vertical:15),border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:Color(0xffd8e2ec))),enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:Color(0xffd8e2ec))),focusedBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide(color:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),width:2))),
          filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(backgroundColor:appMode=='driver'?const Color(0xffe8751a):const Color(0xff0879df),foregroundColor:Colors.white,minimumSize:const Size(48,52),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15)),textStyle:const TextStyle(fontWeight:FontWeight.w800,fontSize:15))),
          navigationBarTheme:NavigationBarThemeData(backgroundColor:Colors.white,indicatorColor:appMode=='driver'?const Color(0xffffeadb):const Color(0xffdcecff),labelTextStyle:WidgetStateProperty.resolveWith((s)=>TextStyle(color:appMode=='driver'?const Color(0xff173b2f):null,fontWeight:s.contains(WidgetState.selected)?FontWeight.w800:FontWeight.w500,fontSize:11))),
        ),
        darkTheme:ThemeData(
          useMaterial3:true,brightness:Brightness.dark,
          colorScheme:ColorScheme.fromSeed(seedColor:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),brightness:Brightness.dark),
          scaffoldBackgroundColor:const Color(0xff101820),
          appBarTheme:AppBarTheme(backgroundColor:appMode=='driver'?const Color(0xff082c22):const Color(0xff101f35),foregroundColor:Colors.white),
          cardTheme:CardThemeData(color:const Color(0xff1b2732),elevation:1,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18))),
        ),
        builder:(context,child)=>Stack(children:[

          child??const SizedBox.shrink(),
          Positioned(left:12,right:12,bottom:12,child:ValueListenableBuilder<String?>(
            valueListenable:_diagnosticLastError,
            builder:(context,error,_) {
              if(error==null)return const SizedBox.shrink();
              return Material(
                elevation:8,
                borderRadius:BorderRadius.circular(12),
                color:Colors.red.shade50,
                child:Padding(
                  padding:const EdgeInsets.all(10),
                  child:Column(
                    mainAxisSize:MainAxisSize.min,
                    crossAxisAlignment:CrossAxisAlignment.stretch,
                    children:[
                      const Text('تم التقاط خطأ في التطبيق',
                        style:TextStyle(fontWeight:FontWeight.bold,color:Colors.red)),
                      Text(error,maxLines:4,overflow:TextOverflow.ellipsis,
                        style:const TextStyle(fontSize:10,color:Colors.black87)),
                      Row(children:[
                        TextButton.icon(
                          onPressed:()=>Clipboard.setData(ClipboardData(text:error)),
                          icon:const Icon(Icons.copy),label:const Text('نسخ')),
                        const Spacer(),
                        TextButton(
                          onPressed:()=>_diagnosticLastError.value=null,
                          child:const Text('إخفاء')),
                      ]),
                    ],
                  ),
                ),
              );
            },
          )),

          Positioned(top:MediaQuery.of(context).padding.top+8,left:12,right:12,child:ValueListenableBuilder<Map<String,String>?>(valueListenable:driverWarningBanner,builder:(context,warning,_) {
            if(warning==null)return const SizedBox.shrink();
            return Material(color:Colors.transparent,child:InkWell(
              borderRadius:BorderRadius.circular(22),
              onTap:(){driverWarningBanner.value=null;_driverWarningHideTimer?.cancel();_driverWarningSoundTimer?.cancel();},
              child:Container(
                padding:const EdgeInsets.symmetric(horizontal:16,vertical:13),
                decoration:BoxDecoration(color:const Color(0xff8f1018),borderRadius:BorderRadius.circular(22),border:Border.all(color:Colors.white,width:1.5),boxShadow:const [BoxShadow(color:Color(0x66000000),blurRadius:18,offset:Offset(0,7))]),
                child:Row(children:[
                  const Icon(Icons.warning_rounded,color:Colors.white,size:30),
                  const SizedBox(width:12),
                  Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[
                    const Text('تحذير من مدير المطعم',style:TextStyle(color:Colors.white,fontWeight:FontWeight.w900,fontSize:14)),
                    Text(warning['title']??'تنبيه',maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w800,fontSize:15)),
                    Text(warning['body']??'',maxLines:2,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontSize:13)),
                  ])),
                  const SizedBox(width:8),
                  const Icon(Icons.volume_up_rounded,color:Colors.white,size:24),
                ]),
              ),
            ));
          })),
        ]),
        home:const LoginPage(),
      ),
    ),
  );
}

class Api {
  String? token;
  String? refreshToken;
  Map<String,dynamic>? user;
  Future<bool> refresh() async {
    refreshToken ??= await secureStore.read(key:'track_refresh_token');
    if(refreshToken==null)return false;
    try{
      final response=await http.post(Uri.parse(apiBase+'/v1/auth/refresh'),headers:{'Content-Type':'application/json'},body:jsonEncode({'refreshToken':refreshToken}));
      if(response.statusCode!=200)return false;
      final data=jsonDecode(response.body) as Map<String,dynamic>;
      token=data['token'];refreshToken=data['refreshToken'];
      await secureStore.write(key:'track_session_token',value:token);
      await secureStore.write(key:'track_refresh_token',value:refreshToken);
      return true;
    }catch(_){return false;}
  }
  Future<http.Response> send(String method,Uri uri,Map<String,String> headers,String encodedBody) =>
    method=='GET'?http.get(uri,headers:headers):http.post(uri,headers:headers,body:encodedBody);
  Future<Map<String,dynamic>> request(String method,String path,{Map<String,dynamic>? body}) async {
    final uri=Uri.parse('$apiBase$path');
    final encoded=jsonEncode(body??{});
    var headers={'Content-Type':'application/json',if(token!=null)'Authorization':'Bearer $token'};
    var response=await send(method,uri,headers,encoded);
    if(response.statusCode==401&&token!=null&&path!='/v1/auth/login'&&path!='/v1/auth/refresh'&&path!='/v1/auth/logout'){
      if(await refresh()){
        headers={'Content-Type':'application/json','Authorization':'Bearer $token'};
        response=await send(method,uri,headers,encoded);
      }
    }
    final data=jsonDecode(response.body) as Map<String,dynamic>;
    if(response.statusCode<200||response.statusCode>=300) throw Exception(data['error']??'request_failed');
    return data;
  }
}
final api=Api();
Widget homeForRole() => api.user?['role']=='restaurant'?const ManagerPage():api.user?['role']=='admin'?const AdminPage():const BikerPage();
Future<void> persistSession() async { if(api.token!=null) await secureStore.write(key:'track_session_token',value:api.token); if(api.refreshToken!=null) await secureStore.write(key:'track_refresh_token',value:api.refreshToken); }
Future<void> clearSession() async { final refresh=api.refreshToken; try{if(api.token!=null)await api.request('POST','/v1/auth/logout',body:{'refreshToken':refresh});}catch(_){} await secureStore.delete(key:'track_session_token');await secureStore.delete(key:'track_refresh_token');api.token=null;api.refreshToken=null;api.user=null; }
Future<void> showNotificationsDialog(BuildContext context,List<Map<String,dynamic>> items,{required String title})async{
 await showDialog<void>(context:context,builder:(ctx)=>AlertDialog(
  title:Row(children:[const Icon(Icons.notifications_active_rounded,color:Color(0xffed7a22)),const SizedBox(width:8),Expanded(child:Text(title))]),
  content:SizedBox(width:420,height:420,child:items.isEmpty?const Center(child:Text('لا توجد إشعارات حالياً')):ListView.separated(itemCount:items.length,separatorBuilder:(_,__)=>const Divider(),itemBuilder:(ctx,i){
   final a=items[i];final message=(a['message']??a['body']??'').toString();final heading=(a['title']??a['biker_name']??'إشعار').toString();
   return ListTile(isThreeLine:message.isNotEmpty,leading:CircleAvatar(backgroundColor:const Color(0xffffeadb),child:Icon(Icons.notifications_rounded,color:a['state']=='gps_off'||a['state']=='internet_lost'?Colors.red:const Color(0xffe8751a))),title:Text(heading,style:const TextStyle(fontWeight:FontWeight.w800)),subtitle:Text(message),);
  })),
  actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
 ));
}
Future<void> showAppSettings(BuildContext context) async {
 bool biometric=(await secureStore.read(key:'biometric_login_enabled'))=='true';
 bool supported=false;
 try { supported=await localAuth.isDeviceSupported() && await localAuth.canCheckBiometrics; } catch (_) {}
 if(!context.mounted)return;
 await showDialog<void>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setDialog)=>AlertDialog(
  title:const Text('إعدادات الحساب'),
  content:Column(mainAxisSize:MainAxisSize.min,children:[
   SwitchListTile(value:biometric,title:const Text('تفعيل الدخول بالبصمة أو الوجه'),subtitle:Text(supported?'استخدم وسيلة الحماية المسجلة في هاتفك.':'هذا الهاتف لا يدعم التحقق البيومتري حالياً.'),onChanged:supported?(value)async{
    if(value){try{final ok=await localAuth.authenticate(localizedReason:'تأكيد تفعيل الدخول البيومتري');if(!ok)return;}catch(_){return;}}
    await secureStore.write(key:'biometric_login_enabled',value:value?'true':'false');
    setDialog(()=>biometric=value);
   }:null),
   const Divider(),
   ListTile(leading:const Icon(Icons.logout,color:Colors.red),title:const Text('تسجيل الخروج'),onTap:()async{
    Navigator.pop(ctx);await clearSession();if(context.mounted)Navigator.of(context).pushAndRemoveUntil(MaterialPageRoute(builder:(_)=>const LoginPage()),(route)=>false);
   }),
  ]),
  actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
 )));
}

Widget buildPreferencesDrawer(BuildContext context){
 return Drawer(child:SafeArea(child:ListView(padding:const EdgeInsets.symmetric(vertical:12),children:[
  ListTile(leading:const Icon(Icons.tune_rounded),title:Text(isEnglish?'Application settings':'إعدادات التطبيق'),subtitle:Text(isEnglish?'Appearance and language':'المظهر واللغة')),
  const Divider(),
  ValueListenableBuilder<ThemeMode>(valueListenable:appThemeMode,builder:(context,mode,_)=>SwitchListTile(
   secondary:Icon(mode==ThemeMode.dark?Icons.dark_mode:Icons.light_mode),
   title:Text(isEnglish?'Night mode':'الوضع الليلي'),
   subtitle:Text(isEnglish?'Switch between dark and light':'التبديل بين الوضع الليلي والنهاري'),
   value:mode==ThemeMode.dark,
   onChanged:(value)async{appThemeMode.value=value?ThemeMode.dark:ThemeMode.light;await secureStore.write(key:'track_theme_mode',value:value?'dark':'light');},
  )),
  ListTile(
   leading:const Icon(Icons.language),
   title:Text(isEnglish?'Language':'اللغة'),
   subtitle:Text(isEnglish?'English':'العربية'),
   trailing:const Icon(Icons.swap_horiz),
   onTap:()async{
    final next=isEnglish?'ar':'en';
    appLocale.value=Locale(next);
    await secureStore.write(key:'track_locale',value:next);
   },
  ),
  const Divider(),
  ListTile(leading:const Icon(Icons.lock_outline),title:Text(isEnglish?'Change password':'تغيير كلمة المرور'),onTap:(){Navigator.pop(context);showChangePasswordDialog(context);}),
  ListTile(leading:const Icon(Icons.fingerprint),title:Text(isEnglish?'Account security':'أمان الحساب'),onTap:(){Navigator.pop(context);showAppSettings(context);}),
  ListTile(leading:const Icon(Icons.logout,color:Colors.red),title:Text(isEnglish?'Sign out':'تسجيل الخروج'),onTap:()async{Navigator.pop(context);await clearSession();if(context.mounted)Navigator.of(context).pushAndRemoveUntil(MaterialPageRoute(builder:(_)=>const LoginPage()),(route)=>false);}),
 ])));
}

Future<void> showChangePasswordDialog(BuildContext context)async{
 final old=TextEditingController(),next=TextEditingController(),confirm=TextEditingController();bool busy=false;String? error;
 await showDialog<void>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setDialog)=>AlertDialog(
  title:const Text('تغيير كلمة المرور'),
  content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
   TextField(controller:old,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور القديمة',border:OutlineInputBorder())),
   const SizedBox(height:10),TextField(controller:next,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور الجديدة (12 حرفاً على الأقل)',border:OutlineInputBorder())),
   const SizedBox(height:10),TextField(controller:confirm,obscureText:true,decoration:const InputDecoration(labelText:'تأكيد كلمة المرور الجديدة',border:OutlineInputBorder())),
   if(error!=null)Padding(padding:const EdgeInsets.only(top:10),child:Text(error!,style:const TextStyle(color:Colors.red))),
  ])),
  actions:[TextButton(onPressed:busy?null:()=>Navigator.pop(ctx),child:const Text('إلغاء')),FilledButton(onPressed:busy?null:()async{
   if(next.text.length<12){setDialog(()=>error='كلمة المرور الجديدة يجب أن تكون 12 حرفاً على الأقل');return;}
   if(next.text!=confirm.text){setDialog(()=>error='تأكيد كلمة المرور غير مطابق');return;}
   setDialog(()=>{busy=true,error=null});
   try{await api.request('POST','/v1/auth/change-password',body:{'oldPassword':old.text,'newPassword':next.text,'confirmPassword':confirm.text});if(ctx.mounted){Navigator.pop(ctx);ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم تغيير كلمة المرور بنجاح')));}}
   catch(e){setDialog(()=>error=e.toString());}
   finally{setDialog(()=>busy=false);}
  },child:Text(busy?'جارٍ الحفظ...':'حفظ كلمة المرور'))]
 )));
}

class LoginPage extends StatefulWidget { const LoginPage({super.key}); @override State<LoginPage> createState()=>_LoginPageState(); }
class _LoginPageState extends State<LoginPage>{
  final username=TextEditingController(),password=TextEditingController(); bool busy=false; String? error;bool hasSavedSession=false;bool restoring=true;
  @override void initState(){super.initState();restoreSession();}
  Future<void> restoreSession()async{
    try{
      final saved=await secureStore.read(key:'track_session_token');
      if(saved==null||saved.isEmpty){if(mounted)setState(()=>restoring=false);return;}
      hasSavedSession=true;api.token=saved;api.refreshToken=await secureStore.read(key:'track_refresh_token');
      // Approved behavior: restore the saved session directly. Biometrics remain optional
      // and must never block the automatic sign-in flow.
      final d=await api.request('GET','/v1/auth/session');
      api.user=Map<String,dynamic>.from(d['user']);
      final role=api.user!['role'];
      if((appMode=='driver'&&role!='biker')||(appMode=='manager'&&role=='biker'))throw Exception('نوع الحساب غير مناسب لهذا التطبيق');
      await persistSession();
      if(mounted)Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>homeForRole()));
    }catch(e){
      final message=e.toString().toLowerCase();
      final invalid=message.contains('unauthorized')||message.contains('refresh_token_invalid')||message.contains('session_invalid')||message.contains('biker_not_assigned')||message.contains('restaurant_not_configured')||message.contains('نوع الحساب غير مناسب');
      if(invalid){await secureStore.delete(key:'track_session_token');await secureStore.delete(key:'track_refresh_token');api.token=null;api.refreshToken=null;api.user=null;if(mounted)setState(()=>hasSavedSession=false);}
      // For network/server interruptions, retain the secure tokens so the next retry
      // can resume the same account instead of forcing another password login.
      if(mounted)setState(() {
        restoring=false;
        error=invalid?e.toString():'تعذر الاتصال بالخادم. احتفظنا بجلسة الدخول؛ أعد المحاولة عند عودة الاتصال.';
      });
    }
  }
  Future<void> login() async {setState(()=>{busy=true,error=null});try{
    final d=await api.request('POST','/v1/auth/login',body:{'username':username.text.trim(),'password':password.text});
    api.token=d['token'];api.refreshToken=d['refreshToken'];api.user=Map<String,dynamic>.from(d['user']);
    final role=api.user!['role'];
    if(role!='restaurant'&&role!='biker'&&role!='admin')throw Exception('نوع الحساب غير مدعوم');
    if(appMode=='driver'&&role!='biker')throw Exception('هذا التطبيق مخصص لحسابات السائقين فقط');
    if(appMode=='manager'&&role=='biker')throw Exception('استخدم تطبيق Track Biker المخصص للسائقين');
    // Persist both tokens immediately after a successful first sign-in. This is what
    // enables one-time credentials entry across app restarts and device reboots.
    await persistSession();
    try { final push=await FirebaseMessaging.instance.getToken(); if(push!=null) await api.request('POST','/v1/device-tokens',body:{'token':push,'platform':'android'}); } catch (_) {}
    if(!mounted)return;
    Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>homeForRole()));
  }catch(e){setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
  @override Widget build(BuildContext context){
    final driver=appMode=='driver';
    final primary=driver?const Color(0xffF47721):const Color(0xff0879df);
    final dark=driver?const Color(0xff21160f):const Color(0xff082d63);
    return Scaffold(
      body:Container(
        decoration:BoxDecoration(gradient:LinearGradient(begin:Alignment.topCenter,end:Alignment.bottomCenter,colors:[dark,driver?const Color(0xfffff1e7):const Color(0xffeaf2fc),driver?const Color(0xfffff8f3):const Color(0xfff2f6fc)],stops:const [0,0.43,1])),
        child:SafeArea(child:Center(child:SingleChildScrollView(
          padding:const EdgeInsets.symmetric(horizontal:22,vertical:28),
          child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:430),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
            const SizedBox(height:10),
            Center(child:Container(width:124,height:124,clipBehavior:Clip.antiAlias,decoration:BoxDecoration(borderRadius:BorderRadius.circular(30),boxShadow:[BoxShadow(color:primary.withOpacity(.24),blurRadius:28,spreadRadius:2)]),child:SvgPicture.asset(driver?'assets/track_biker_icon.svg':'assets/track_manager_icon.svg',fit:BoxFit.cover))),
            const SizedBox(height:18),
            Text(driver?'Track Biker':'Track Manager',textAlign:TextAlign.center,style:TextStyle(fontSize:30,fontWeight:FontWeight.w900,color:Colors.white,letterSpacing:.2)),
            Text(driver?'تطبيق السائقين والتتبع المباشر':'لوحة الإدارة ومراقبة السائقين',textAlign:TextAlign.center,style:const TextStyle(fontSize:14,color:Colors.white70,fontWeight:FontWeight.w600)),
            const SizedBox(height:30),
            Container(
              padding:const EdgeInsets.all(22),
              decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(26),boxShadow:const [BoxShadow(color:Color(0x22051b35),blurRadius:24,offset:Offset(0,10))]),
              child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
                Text('مرحباً بعودتك',textAlign:TextAlign.right,style:TextStyle(fontSize:23,fontWeight:FontWeight.w900,color:dark)),
                const SizedBox(height:5),
                const Text('سجّل الدخول للمتابعة إلى حسابك',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54)),
                const SizedBox(height:22),
                TextField(controller:username,textDirection:TextDirection.ltr,textAlign:TextAlign.right,decoration:const InputDecoration(labelText:'اسم المستخدم',prefixIcon:Icon(Icons.person_outline))),
                const SizedBox(height:13),
                TextField(controller:password,obscureText:true,textAlign:TextAlign.right,decoration:const InputDecoration(labelText:'كلمة المرور',prefixIcon:Icon(Icons.lock_outline))),
                if(error!=null)Padding(padding:const EdgeInsets.only(top:12),child:Text(error!,style:const TextStyle(color:Colors.red),textAlign:TextAlign.center)),
                const SizedBox(height:20),
                FilledButton.icon(onPressed:busy||restoring?null:login,icon:const Icon(Icons.login),label:Text(busy?'جارٍ الدخول...':'تسجيل الدخول')),
                if(restoring)const Padding(padding:EdgeInsets.only(top:14),child:Center(child:CircularProgressIndicator())),
                if(hasSavedSession&&!restoring)Padding(padding:const EdgeInsets.only(top:10),child:OutlinedButton.icon(onPressed:busy?null:restoreSession,icon:const Icon(Icons.refresh),label:const Text('إعادة محاولة الدخول التلقائي'))),
                if(hasSavedSession&&!restoring)Padding(padding:const EdgeInsets.only(top:8),child:Text('حسابك محفوظ على هذا الجهاز؛ لا حاجة لإعادة إدخال كلمة المرور.',textAlign:TextAlign.center,style:TextStyle(color:primary,fontWeight:FontWeight.w700))),
              ]),
            ),
            const SizedBox(height:18),
            Text('تتبع مباشر • إدارة آمنة • مزامنة فورية',textAlign:TextAlign.center,style:TextStyle(color:dark.withOpacity(.75),fontWeight:FontWeight.w700,fontSize:12)),
          ])),
        ))),
      ),
    );
  }
}


class AdminPage extends StatefulWidget {const AdminPage({super.key});@override State<AdminPage> createState()=>_AdminPageState();}
class _AdminPageState extends State<AdminPage>{
  List<Map<String,dynamic>> restaurants=[];String? selected;String? error;bool busy=false;String search='';
  final name=TextEditingController(),username=TextEditingController(),password=TextEditingController();
  @override void initState(){super.initState();load();}
  Future<void> load()async{try{final d=await api.request('GET','/v1/admin/restaurants');if(mounted)setState(()=>restaurants=List<Map<String,dynamic>>.from(d['restaurants']));}catch(e){if(mounted)setState(()=>error=e.toString());}}
  Future<void> createRestaurant()async{
    final n=TextEditingController(),desc=TextEditingController(),p=TextEditingController(),address=TextEditingController(),lat=TextEditingController(),lon=TextEditingController();
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('إضافة مطعم جديد'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
      TextField(controller:n,decoration:const InputDecoration(labelText:'اسم المطعم')),
      TextField(controller:desc,decoration:const InputDecoration(labelText:'وصف مختصر')),
      TextField(controller:p,keyboardType:TextInputType.phone,decoration:const InputDecoration(labelText:'هاتف المطعم')),
      TextField(controller:address,decoration:const InputDecoration(labelText:'العنوان')),
    ])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('إضافة المطعم'))]));
    if(ok==true){if(n.text.trim().length<2){setState(()=>error='اكتب اسم المطعم بشكل صحيح');return;}setState(()=>{busy=true,error=null});try{final d=await api.request('POST','/v1/admin/restaurants',body:{'name':n.text.trim(),'description':desc.text.trim(),'phone':p.text.trim(),'addressText':address.text.trim(),if(lat.text.trim().isNotEmpty)'latitude':double.parse(lat.text.trim()),if(lon.text.trim().isNotEmpty)'longitude':double.parse(lon.text.trim())});final item=Map<String,dynamic>.from(d['restaurant']);setState(()=>{restaurants.add(item),selected=item['id'].toString()});}catch(e){setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
  }
  Future<void> startAdminChat()async{
    try{
      final data=await api.request('GET','/v1/admin/bikers');
      final list=List<Map<String,dynamic>>.from(data['bikers']);
      if(list.isEmpty){setState(()=>error='لا يوجد سائقون مرتبطون بالمطاعم بعد');return;}
      Map<String,dynamic>? chosen=list.first;
      final ok=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
        title:const Text('اختيار سائق للمراسلة'),
        content:DropdownButtonFormField<Map<String,dynamic>>(value:chosen,items:list.map((b)=>DropdownMenuItem(value:b,child:Text(b['restaurant_name'].toString()+' • '+b['full_name'].toString()))).toList(),onChanged:(v)=>refresh(()=>chosen=v)),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('فتح المحادثة'))],
      )));
      if(ok!=true||chosen==null)return;
      final conv=await api.request('POST','/v1/chat/conversations',body:{'restaurantId':chosen!['restaurant_id'],'bikerUserId':chosen!['biker_user_id']});
      final c=Map<String,dynamic>.from(conv['conversation']);
      if(mounted)await Navigator.push(context,MaterialPageRoute(builder:(_)=>ChatPage(conversationId:c['id'].toString(),title:chosen!['full_name'].toString(),restaurantId:c['restaurant_id'].toString(),bikerUserId:c['biker_user_id'].toString())));
    }catch(e){if(mounted)setState(()=>error=e.toString());}
  }
  Future<void> createManager()async{if(selected==null){setState(()=>error='اختر المطعم أولاً');return;}setState(()=>{busy=true,error=null});try{final d=await api.request('POST','/v1/admin/restaurants/$selected/manager',body:{'fullName':name.text.trim(),'username':username.text.trim(),'password':password.text});if(mounted){setState(()=>error='تم إنشاء حساب صاحب المطعم بنجاح');name.clear();username.clear();password.clear();await load();}}catch(e){if(mounted)setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
  @override Widget build(BuildContext context){
    final shown=restaurants.where((r)=>(r['name']??'').toString().toLowerCase().contains(search.toLowerCase())).toList();
    return Scaffold(backgroundColor:const Color(0xfff2f6fc),appBar:AppBar(backgroundColor:const Color(0xff082b55),foregroundColor:Colors.white,title:const Text('Track Manager • المدير العام',style:TextStyle(fontWeight:FontWeight.bold)),actions:[IconButton(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const ChatInboxPage())),icon:const Icon(Icons.chat_bubble_outline),tooltip:'المحادثات'),IconButton(onPressed:()=>showChangePasswordDialog(context),icon:const Icon(Icons.lock_reset_rounded),tooltip:'تغيير كلمة المرور'),IconButton(onPressed:()=>showAppSettings(context),icon:const Icon(Icons.settings),tooltip:'الإعدادات'),IconButton(onPressed:load,icon:const Icon(Icons.refresh),tooltip:'تحديث')]),
      body:ListView(padding:const EdgeInsets.all(16),children:[
        Container(padding:const EdgeInsets.all(20),decoration:BoxDecoration(gradient:const LinearGradient(colors:[Color(0xff082d63),Color(0xff0879df)]),borderRadius:BorderRadius.circular(22)),child:Row(children:[const Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('مرحباً بك في Track Manager',style:TextStyle(color:Colors.white70)),SizedBox(height:6),Text('إدارة النظام',style:TextStyle(color:Colors.white,fontSize:24,fontWeight:FontWeight.bold)),Text('تحكم بالمطاعم وحسابات أصحابها',style:TextStyle(color:Colors.white70))])),Container(width:58,height:58,decoration:BoxDecoration(color:Colors.white.withOpacity(.14),borderRadius:BorderRadius.circular(18)),child:const Icon(Icons.shield_outlined,color:Colors.white,size:34))])),
        const SizedBox(height:14),
        Row(children:[Expanded(child:_adminStat('المطاعم المسجلة','${restaurants.length}',Icons.storefront_rounded)),const SizedBox(width:10),Expanded(child:_adminStat('حسابات الإدارة','${restaurants.where((r)=>r['owner_user_id']!=null).length}',Icons.verified_user_rounded))]),
        const SizedBox(height:18),
        FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:const Color(0xff1769c2),padding:const EdgeInsets.symmetric(vertical:16),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15))),onPressed:busy?null:createRestaurant,icon:const Icon(Icons.add_business_rounded),label:const Text('إضافة مطعم جديد',style:TextStyle(fontWeight:FontWeight.bold))),
        const SizedBox(height:8),OutlinedButton.icon(onPressed:startAdminChat,icon:const Icon(Icons.chat),label:const Text('مراسلة سائق')),
        const SizedBox(height:18),
        const Text('المطاعم',style:TextStyle(fontSize:20,fontWeight:FontWeight.bold,color:Color(0xff173b2f))),
        const SizedBox(height:8),TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(hintText:'ابحث عن مطعم...',prefixIcon:const Icon(Icons.search),filled:true,fillColor:Colors.white,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),
        const SizedBox(height:10),
        if(shown.isEmpty)Container(padding:const EdgeInsets.all(22),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(16)),child:const Column(children:[Icon(Icons.store_mall_directory_outlined,size:42,color:Color(0xff6b8b7c)),SizedBox(height:8),Text('لا توجد مطاعم بعد. أضف أول مطعم للبدء.')]))
        else ...shown.map((r)=>Card(color:Colors.white,elevation:0,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15),side:const BorderSide(color:Color(0xffe1eae4))),child:ListTile(leading:Container(width:44,height:44,decoration:BoxDecoration(color:const Color(0xffe8f1ff),borderRadius:BorderRadius.circular(13)),child:const Icon(Icons.storefront_rounded,color:Color(0xff0879df))),title:Text(r['name']??'مطعم',style:const TextStyle(fontWeight:FontWeight.bold)),subtitle:Text(r['owner_user_id']==null?'بانتظار تعيين صاحب المطعم':'حساب صاحب المطعم مرتبط'),trailing:const Icon(Icons.chevron_left),onTap:()=>setState(()=>selected=r['id'].toString())))),
        const SizedBox(height:16),Container(padding:const EdgeInsets.all(16),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(18),border:Border.all(color:const Color(0xffdce8f7))),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          const Text('إنشاء حساب صاحب مطعم',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:Color(0xff173b2f))),const SizedBox(height:10),
          DropdownButtonFormField<String>(value:selected,decoration:const InputDecoration(labelText:'اختر المطعم',border:OutlineInputBorder()),items:restaurants.map((r)=>DropdownMenuItem(value:r['id'].toString(),child:Text(r['name']))).toList(),onChanged:(v)=>setState(()=>selected=v)),
          const SizedBox(height:10),TextField(controller:name,decoration:const InputDecoration(labelText:'اسم صاحب المطعم',border:OutlineInputBorder())),
          const SizedBox(height:10),TextField(controller:username,decoration:const InputDecoration(labelText:'اسم المستخدم',border:OutlineInputBorder())),
          const SizedBox(height:10),TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور (12 حرفاً على الأقل)',border:OutlineInputBorder())),
          if(error!=null)Padding(padding:const EdgeInsets.only(top:10),child:Text(error!,style:const TextStyle(color:Colors.red))),
          const SizedBox(height:12),FilledButton(onPressed:busy?null:createManager,style:FilledButton.styleFrom(backgroundColor:const Color(0xff1769c2),padding:const EdgeInsets.symmetric(vertical:14)),child:Text(busy?'جارٍ الحفظ...':'إنشاء حساب صاحب المطعم')),
        ])),
      ]));
  }
}
Widget _adminStat(String title,String value,IconData icon)=>Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(16),border:Border.all(color:const Color(0xffdce8f7))),child:Row(children:[Icon(icon,color:const Color(0xff1769c2)),const SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(value,style:const TextStyle(fontSize:22,fontWeight:FontWeight.bold)),Text(title,style:const TextStyle(fontSize:12,color:Colors.black54))]))]));
class ManagerPage extends StatefulWidget {const ManagerPage({super.key});@override State<ManagerPage> createState()=>_ManagerPageState();}
class _ManagerPageState extends State<ManagerPage>{
  Driver _driverForBiker(Map<String, dynamic> biker) {
    final id = biker['id']?.toString();
    Map<String, dynamic>? location;
    for (final item in locations) {
      if (item['biker_user_id']?.toString() == id) {
        location = item;
        break;
      }
    }
    // The bikers endpoint also carries its latest joined location. Use it when
    // the separate live-locations response has not arrived yet.
    if (location == null && biker['recorded_at'] != null) {
      location = biker;
    }
    final onShift = shifts.any((shift) =>
      shift['biker_user_id']?.toString() == id &&
      ['active', 'end_requested'].contains(shift['status']));
    Map<String, dynamic>? latestConnectivity;
    for (final alert in connectivityAlerts) {
      if (alert['biker_user_id']?.toString() != id) continue;
      if (latestConnectivity == null) {
        latestConnectivity = alert;
      } else {
        final currentTime = alert['detected_at'] == null
            ? DateTime.fromMillisecondsSinceEpoch(0)
            : DateTime.parse(alert['detected_at'].toString());
        final latestTime = latestConnectivity['detected_at'] == null
            ? DateTime.fromMillisecondsSinceEpoch(0)
            : DateTime.parse(latestConnectivity['detected_at'].toString());
        if (currentTime.isAfter(latestTime)) latestConnectivity = alert;
      }
    }
    final gpsEnabled = location != null &&
        location['gps_enabled'] != false &&
        latestConnectivity?['state'] != 'gps_off';
    return Driver.fromServer(
      biker: biker,
      location: location,
      onShift: onShift,
      gpsEnabled: gpsEnabled,
    );
  }

  List<Driver> get driverModels => bikers.map(_driverForBiker).toList();

  Future<void> sendQuickAlert(Map<String, dynamic> biker, String message) async {
    try {
      await api.request('POST', '/v1/restaurant/bikers/${biker['id']}/alerts', body: {
        'type': 'general',
        'title': 'تنبيه من إدارة المطعم',
        'message': message,
        'severity': 'warning',
      });
      await load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم إرسال التنبيه إلى ${biker['full_name'] ?? 'السائق'}')),
        );
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  final GlobalKey<ManagerShellState> shellKey = GlobalKey<ManagerShellState>();
  double? restaurantLat, restaurantLng;
  List<Map<String,dynamic>> locations=[];List<Map<String,dynamic>> requests=[];List<Map<String,dynamic>> bikers=[];List<Map<String,dynamic>> shifts=[];List<Map<String,dynamic>> alerts=[];List<Map<String,dynamic>> connectivityAlerts=[];List<Map<String,dynamic>> reports=[];List<Map<String,dynamic>> roadReports=[];Timer? timer;io.Socket? socket;String? error;
  @override void initState(){super.initState();load();loadRestaurantLocation();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('biker:location',(data){if(data is Map){final incoming=Map<String,dynamic>.from(data);Map<String,dynamic>? biker;for(final item in bikers){if(item['id']==incoming['biker_user_id']){biker=item;break;}}final name=(incoming['biker_name']??incoming['full_name']??biker?['full_name']??'سائق').toString();incoming['biker_name']=name.isEmpty?'سائق':name;incoming['photo_url']??=biker?['photo_url'];if(mounted)setState(()=>locations=[...locations.where((x)=>x['biker_user_id']!=incoming['biker_user_id']),incoming]);}else{load();}});socket!.on('biker:connectivity',(data){if(data is Map){final incoming=Map<String,dynamic>.from(data);if(mounted)setState(()=>connectivityAlerts=[incoming,...connectivityAlerts.where((a)=>a['id']!=incoming['id'])]);}});socket!.on('shift:end_request',(_)=>load());socket!.on('biker:road_report',(data){if(data is Map&&mounted){final report=Map<String,dynamic>.from(data);setState(()=>roadReports=[report,...roadReports.where((x)=>x['id']!=report['id'])]);}});socket!.on('biker:road_report_update',(_)=>loadRoadReports());timer=Timer.periodic(const Duration(seconds:15),(_)=>load());}
  Future<void> loadRestaurantLocation() async {
    try {
      // Existing restaurant weather endpoint returns the restaurant's saved coordinates.
      final result = await api.request('GET', '/v1/restaurant/weather');
      final lat = result['latitude'];
      final lng = result['longitude'];
      if (mounted && lat != null && lng != null) {
        setState(() {
          restaurantLat = (lat as num).toDouble();
          restaurantLng = (lng as num).toDouble();
        });
      }
    } catch (_) {
      // The API returns 409 when the restaurant has no saved location.
      // Keep the dashboard usable without inventing a restaurant marker.
    }
  }

  List<LiveDriver> get liveDrivers {
    // Keep every restaurant-assigned driver visible, including off-shift drivers
    // and drivers who have not sent a GPS location. Never invent map coordinates.
    return bikers.map((biker) {
      final id = biker['id']?.toString();
      Map<String, dynamic>? location;
      for (final candidate in locations) {
        if (candidate['biker_user_id']?.toString() == id) {
          location = candidate;
          break;
        }
      }
      location ??= biker['recorded_at'] != null ? biker : null;
      final rawLat = location?['latitude'] ?? biker['latitude'];
      final rawLng = location?['longitude'] ?? biker['longitude'];
      final rawHeading = location?['heading'] ?? biker['heading'];
      final heading = rawHeading is num
          ? rawHeading.toDouble()
          : double.tryParse(rawHeading?.toString() ?? '') ?? 0.0;
      return LiveDriver(
        info: _driverForBiker(biker),
        id: id ?? '',
        avatarUrl: (location?['photo_url'] ?? biker['photo_url'])?.toString(),
        heading: heading,
        lat: rawLat is num ? rawLat.toDouble() : double.tryParse(rawLat?.toString() ?? ''),
        lng: rawLng is num ? rawLng.toDouble() : double.tryParse(rawLng?.toString() ?? ''),
      );
    }).toList();
  }

  Widget _managerMap(List<LiveDriver> drivers) {
    return TrackMapsLiveMap(
      mapboxToken: mapboxAccessToken,
      drivers: [
        for (final driver in drivers)
          if (driver.lat != null && driver.lng != null)
            TrackMapLiveDriver(
              id: driver.id,
              name: driver.info.name,
              latitude: driver.lat!,
              longitude: driver.lng!,
              status: driver.label,
              speedKmh: driver.info.speed,
              color: driver.color,
              avatarUrl: driver.avatarUrl,
              heading: driver.heading,
            ),
      ],
      roadReports: [
        for (final report in roadReports)
          if (double.tryParse(report['latitude']?.toString() ?? '') != null && double.tryParse(report['longitude']?.toString() ?? '') != null)
            TrackMapRoadReport(
              id: report['id'].toString(), type: report['report_type']?.toString() ?? 'other',
              status: report['status']?.toString() ?? 'new', bikerName: report['biker_name']?.toString() ?? 'سائق',
              latitude: double.parse(report['latitude'].toString()), longitude: double.parse(report['longitude'].toString()),
            ),
      ],
      onRoadReportTap: (report) {
        final matches = roadReports.where((item) => item['id']?.toString() == report.id);
        if (matches.isNotEmpty) showRoadReportDetails(matches.first);
      },
      restaurantLatitude: restaurantLat,
      restaurantLongitude: restaurantLng,
      onDriverDetails: (driver) => showRouteHistory(driver.id, driver.name),
    );
  }

  Future<void> load()async{try{final a=await api.request('GET','/v1/restaurant/live-locations');final b=await api.request('GET','/v1/restaurant/shift-end-requests');final c=await api.request('GET','/v1/restaurant/bikers');final d=await api.request('GET','/v1/restaurant/shifts');final e=await api.request('GET','/v1/restaurant/alerts');final f=await api.request('GET','/v1/restaurant/reports/shifts');final g=await api.request('GET','/v1/restaurant/connectivity-alerts');final rr=await api.request('GET','/v1/restaurant/road-reports');if(mounted)setState(()=>{roadReports=List<Map<String,dynamic>>.from(rr['reports']??[]),connectivityAlerts=List<Map<String,dynamic>>.from(g['alerts']),locations=List<Map<String,dynamic>>.from(a['locations']).map((loc){Map<String,dynamic>? matched;for(final candidate in List<Map<String,dynamic>>.from(c['bikers'])){if(candidate['id']==loc['biker_user_id']){matched=candidate;break;}}return {...loc,'photo_url':loc['photo_url']??matched?['photo_url']};}).toList(),requests=List<Map<String,dynamic>>.from(b['requests']),bikers=List<Map<String,dynamic>>.from(c['bikers']),shifts=List<Map<String,dynamic>>.from(d['shifts']),alerts=List<Map<String,dynamic>>.from(e['alerts']),reports=List<Map<String,dynamic>>.from(f['reports']),error=null});}catch(e){if(mounted)setState(()=>error=e.toString());}}


  Future<void> loadRoadReports() async {
    try {
      final result=await api.request('GET','/v1/restaurant/road-reports');
      if(!mounted)return;
      setState(()=>roadReports=List<Map<String,dynamic>>.from(result['reports']??[]));
    } catch(e) {
      if(mounted)setState(()=>error='تعذر تحميل بلاغات الطريق: $e');
    }
  }

  String _roadReportType(String? type)=>const {
    'traffic':'ازدحام مروري','accident':'حادث','road_closed':'طريق مغلق',
    'checkpoint':'سيطرة أو نقطة تفتيش','obstacle':'عائق على الطريق','other':'أخرى',
  }[type]??'بلاغ طريق';

  String _roadReportStatus(String? status)=>const {
    'new':'جديد','acknowledged':'تم الاستلام','resolved':'تم الحل','dismissed':'مستبعد',
  }[status]??'غير معروف';

  Future<void> updateRoadReport(Map<String,dynamic> report,String status,String note) async {
    try {
      await api.request('PATCH','/v1/restaurant/road-reports/${report['id']}',body:{
        'status':status,'managerNote':note,
      });
      await loadRoadReports();
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم تحديث حالة البلاغ وإبلاغ السائق.')));
    } catch(e) {
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحديث البلاغ: $e')));
    }
  }

  Future<void> showRoadReportImage(String path) async {
    try {
      final signed=await api.request('POST','/v1/storage/download-url',body:{'path':path});
      if(!mounted)return;
      showDialog<void>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('صورة البلاغ'),
        content:InteractiveViewer(child:Image.network(signed['signedUrl'].toString(),fit:BoxFit.contain,errorBuilder:(_,__,___)=>const Text('تعذر تحميل الصورة.'))),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
      ));
    } catch(e) {
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر فتح صورة البلاغ: $e')));
    }
  }

  Future<void> showRoadReportMap(Map<String,dynamic> report) async {
    final lat=double.tryParse(report['latitude']?.toString()??'');
    final lng=double.tryParse(report['longitude']?.toString()??'');
    if(lat==null||lng==null){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('إحداثيات البلاغ غير متوفرة.')));return;}
    final name=(report['biker_name']??'السائق').toString();
    final driver=LiveDriver(
      info:Driver.fromServer(biker:{'id':report['biker_user_id'],'full_name':name,'phone':''},location:{'latitude':lat,'longitude':lng,'speed':0},onShift:true,gpsEnabled:true),
      id:report['biker_user_id'].toString(),lat:lat,lng:lng,
    );
    await Navigator.push(context,MaterialPageRoute(builder:(_)=>Scaffold(
      appBar:AppBar(title:Text('موقع البلاغ • $name')),
      body:TrackMapsLiveMap(
        mapboxToken:mapboxAccessToken,
        drivers:[TrackMapLiveDriver(id:driver.id,name:name,latitude:lat,longitude:lng,status:'موقع البلاغ',speedKmh:0,color:const Color(0xffd97706),heading:0)],
        restaurantLatitude:restaurantLat,restaurantLongitude:restaurantLng,
      ),
    )));
  }

  Future<void> showRoadReportDetails(Map<String,dynamic> report) async {
    final note=TextEditingController(text:(report['manager_note']??'').toString());
    final created=DateTime.tryParse(report['created_at']?.toString()??'');
    await showDialog<void>(context:context,builder:(ctx)=>AlertDialog(
      title:Text(_roadReportType(report['report_type']?.toString())),
      content:SizedBox(width:360,child:SingleChildScrollView(child:Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[
        Text('السائق: ${report['biker_name']??'غير معروف'}'),
        if(created!=null)Text('وقت البلاغ: ${created.toLocal()}'),
        Text('الحالة: ${_roadReportStatus(report['status']?.toString())}'),
        if(report['description']?.toString().isNotEmpty==true)Text(report['description'].toString()),
        Text('الإحداثيات: ${report['latitude']}, ${report['longitude']}'),
        Wrap(children:[
          TextButton.icon(onPressed:(){Navigator.pop(ctx);showRoadReportMap(report);},icon:const Icon(Icons.map_outlined),label:const Text('فتح الموقع')),
          if(report['image_path']!=null)TextButton.icon(onPressed:(){Navigator.pop(ctx);showRoadReportImage(report['image_path'].toString());},icon:const Icon(Icons.image_outlined),label:const Text('الصورة')),
        ]),
        if(report['status']=='new'||report['status']=='acknowledged')TextField(controller:note,maxLength:500,decoration:const InputDecoration(labelText:'ملاحظة الإدارة')),
      ]))),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق')),
        if(report['status']=='new'||report['status']=='acknowledged')TextButton(onPressed:(){Navigator.pop(ctx);updateRoadReport(report,'acknowledged',note.text);},child:const Text('استلام')),
        if(report['status']=='new'||report['status']=='acknowledged')FilledButton(onPressed:(){Navigator.pop(ctx);updateRoadReport(report,'resolved',note.text);},child:const Text('تم الحل')),
      ],
    ));
    note.dispose();
  }

  Future<void> showRoadReports() async {
    await loadRoadReports();
    if(!mounted)return;
    await showDialog<void>(context:context,builder:(dialogContext)=>StatefulBuilder(builder:(ctx,refresh){
      final sorted=[...roadReports]..sort((a,b){
        final aNew=a['status']=='new'?0:1,bNew=b['status']=='new'?0:1;
        return aNew.compareTo(bNew);
      });
      return AlertDialog(
        title:Row(children:[
          const Expanded(child:Text('بلاغات الطريق')),
          IconButton(onPressed:()async{await loadRoadReports();refresh((){});},icon:const Icon(Icons.refresh)),
        ]),
        content:SizedBox(width:560,height:600,child:sorted.isEmpty
          ?const Center(child:Text('لا توجد بلاغات طريق حتى الآن.'))
          :ListView.separated(itemCount:sorted.length,separatorBuilder:(_,__)=>const Divider(),itemBuilder:(context,index){
            final report=sorted[index];
            final status=(report['status']??'new').toString();
            final created=report['created_at']?.toString();
            final date=created==null?'':DateTime.tryParse(created)?.toLocal().toString().substring(0,16)??created;
            final note=TextEditingController(text:(report['manager_note']??'').toString());
            final lat=report['latitude'],lng=report['longitude'];
            return Card(
              child:Padding(padding:const EdgeInsets.all(10),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
                Row(children:[
                  const Icon(Icons.report_problem,color:Color(0xffd97706)),
                  const SizedBox(width:8),
                  Expanded(child:Text(_roadReportType(report['report_type']?.toString()),style:const TextStyle(fontWeight:FontWeight.w900))),
                  Chip(label:Text(_roadReportStatus(status))),
                ]),
                Text('السائق: ${report['biker_name']??'غير معروف'}'),
                if(date.isNotEmpty)Text('وقت البلاغ: $date',style:const TextStyle(fontSize:12,color:Colors.grey)),
                if(report['description']?.toString().isNotEmpty==true)Padding(padding:const EdgeInsets.only(top:6),child:Text(report['description'].toString())),
                Text('الموقع: $lat, $lng',style:const TextStyle(fontSize:12)),
                Wrap(spacing:4,children:[
                  TextButton.icon(onPressed:()=>showRoadReportMap(report),icon:const Icon(Icons.map_outlined),label:const Text('عرض الموقع')),
                  if(report['image_path']!=null)TextButton.icon(onPressed:()=>showRoadReportImage(report['image_path'].toString()),icon:const Icon(Icons.image_outlined),label:const Text('عرض الصورة')),
                ]),
                if(status=='new'||status=='acknowledged')...[
                  TextField(controller:note,maxLength:500,decoration:const InputDecoration(labelText:'ملاحظة للإدارة / السائق',isDense:true)),
                  Wrap(alignment:WrapAlignment.end,children:[
                    TextButton(onPressed:()=>updateRoadReport(report,'dismissed',note.text),child:const Text('استبعاد')),
                    TextButton(onPressed:()=>updateRoadReport(report,'acknowledged',note.text),child:const Text('استلام البلاغ')),
                    FilledButton(onPressed:()=>updateRoadReport(report,'resolved',note.text),child:const Text('تم الحل')),
                  ]),
                ] else if(report['manager_note']?.toString().isNotEmpty==true)
                  Text('ملاحظة الإدارة: ${report['manager_note']}',style:const TextStyle(color:Colors.black54)),
              ])),
            );
          })),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
      );
    }));
  }

  Future<void> startChat(Map<String,dynamic> biker)async{
    try{
      final d=await api.request('POST','/v1/chat/conversations',body:{'bikerUserId':biker['id'].toString()});
      final conv=Map<String,dynamic>.from(d['conversation']);
      if(mounted)await Navigator.push(context,MaterialPageRoute(builder:(_)=>ChatPage(conversationId:conv['id'].toString(),title:(biker['full_name']??'السائق').toString(),restaurantId:conv['restaurant_id'].toString(),bikerUserId:biker['id'].toString())));
    }catch(e){if(mounted)setState(()=>error=e.toString());}
  }
  Future<void> checkWeather()async{
    try{
      final d=await api.request('GET','/v1/restaurant/weather');
      final current=Map<String,dynamic>.from(d['current']);
      final hourly=Map<String,dynamic>.from(d['hourly']??{});
      final probs=List<dynamic>.from(hourly['precipitation_probability']??[]);
      final maxProb=probs.isEmpty?0:probs.map((v)=>int.tryParse(v.toString())??0).reduce((x,y)=>x>y?x:y);
      if(!mounted)return;
      showDialog<void>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('حالة الطقس عند المطعم'),
        content:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text('المصدر: '+d['source'].toString()),
          Text('وقت الرصد: '+current['time'].toString()),
          Text('الأمطار الحالية: '+current['precipitation'].toString()+' ملم'),
          Text('احتمال الأمطار خلال الساعات القادمة: '+maxProb.toString()+'%'),
          Text('سرعة الرياح: '+current['wind_speed_10m'].toString()+' كم/س'),
          const SizedBox(height:8),
          const Text('هذه قراءة آلية من مصدر الطقس وليست إثباتاً على تقصير السائق.'),
        ]),
        actions:[
          TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق')),
          FilledButton(onPressed:()async{
            try{
              final result=await api.request('POST','/v1/restaurant/weather/notify');
              if(ctx.mounted)Navigator.pop(ctx);
              if(mounted){final count=result['sent']??0;ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(count==0?'لا توجد أمطار تستدعي التنبيه حالياً.':'تم إرسال تنبيه الطقس إلى '+count.toString()+' سائق.')));}
            }catch(e){if(ctx.mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر إرسال تنبيه الطقس: '+e.toString())));}
          },child:const Text('فحص وإرسال تنبيه المطر')),
        ],
      ));
    }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر فحص الطقس: '+e.toString())));}
  }
  Future<void> addBiker()async{
    final name=TextEditingController(),username=TextEditingController(),password=TextEditingController();
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('إضافة سائق'),content:Column(mainAxisSize:MainAxisSize.min,children:[
      TextField(controller:name,decoration:const InputDecoration(labelText:'اسم السائق')),
      TextField(controller:username,decoration:const InputDecoration(labelText:'اسم المستخدم')),
      TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة مرور مؤقتة')),
    ]),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('إنشاء الحساب'))]));
    if(ok==true){try{await api.request('POST','/v1/restaurant/bikers',body:{'fullName':name.text,'username':username.text,'password':password.text,'vehicleType':'motorcycle'});await load();}catch(e){setState(()=>error=e.toString());}}
  }
  final ImagePicker documentPicker=ImagePicker();
  static const Map<String,String> documentLabels={
    'national_front':'البطاقة الوطنية - الوجه الأمامي',
    'national_back':'البطاقة الوطنية - الوجه الخلفي',
    'residence_front':'بطاقة السكن - الوجه الأمامي',
    'residence_back':'بطاقة السكن - الوجه الخلفي',
  };
  Future<void> uploadEmployeeDocument(Map<String,dynamic> biker,String documentType)async{
    String? cardNumber;
    if(documentType.endsWith('_front')){
      final number=TextEditingController();
      final entered=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:Text(documentType.startsWith('national')?'رقم البطاقة الوطنية':'رقم بطاقة السكن'),
        content:TextField(controller:number,keyboardType:TextInputType.text,decoration:const InputDecoration(labelText:'رقم البطاقة',hintText:'أدخل الرقم كما هو في الوثيقة')),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('متابعة'))],
      ));
      if(entered!=true||number.text.trim().isEmpty){number.dispose();return;}
      cardNumber=number.text.trim();
      number.dispose();
    }
    final picked=await documentPicker.pickImage(source:ImageSource.gallery,imageQuality:88,maxWidth:2200);
    if(picked==null)return;
    try{
      final bytes=await picked.readAsBytes();
      final name=picked.name.toLowerCase();
      final mime=name.endsWith('.png')?'image/png':name.endsWith('.webp')?'image/webp':'image/jpeg';
      final up=await api.request('POST','/v1/storage/upload-url',body:{
        'purpose':'employee_document','documentType':documentType,
        'restaurantId':api.user?['restaurantId'],'bikerUserId':biker['id'],
        'contentType':mime,'sizeBytes':bytes.length,
      });
      final response=await http.put(Uri.parse(up['uploadUrl']),headers:{'Content-Type':mime},body:bytes);
      if(response.statusCode<200||response.statusCode>=300)throw Exception('تعذر رفع صورة الوثيقة');
      await api.request('POST','/v1/restaurant/bikers/${biker['id']}/documents',body:{'documentType':documentType,'storagePath':up['path'],'cardNumber':cardNumber});
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم حفظ ${documentLabels[documentType]} بشكل خاص')));
    }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر حفظ الوثيقة: $e')));}
  }
  Future<void> showEmployeeDocuments(Map<String,dynamic> biker)async{
    List<Map<String,dynamic>> docs=[];
    try{final d=await api.request('GET','/v1/restaurant/bikers/${biker['id']}/documents');docs=List<Map<String,dynamic>>.from(d['documents']);}
    catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحميل ملف الموظف: $e')));return;}
    if(!mounted)return;
    await showDialog<void>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
      title:Text('ملف الموظف • ${biker['full_name']??'السائق'}'),
      content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:documentLabels.entries.map((entry){
        final found=docs.where((x)=>x['document_type']==entry.key).toList();
        final exists=found.isNotEmpty;
        return Card(child:ListTile(
          leading:Icon(exists?Icons.verified_user:Icons.upload_file,color:exists?Colors.green:Colors.blue),
          title:Text(entry.value,style:const TextStyle(fontSize:13,fontWeight:FontWeight.w700)),
          subtitle:Text(exists?'تم رفع الوثيقة${found.first['card_number']==null?'':' • الرقم: ${found.first['card_number']}'}':'لم يتم رفعها بعد'),
          onTap:exists?()async{
            try{
              final signed=await api.request('POST','/v1/storage/download-url',body:{'path':found.first['storage_path']});
              if(ctx.mounted)showDialog<void>(context:ctx,builder:(preview)=>AlertDialog(
                title:Text(entry.value),
                content:InteractiveViewer(child:Image.network(signed['signedUrl'],fit:BoxFit.contain,errorBuilder:(_,__,___)=>const Text('تعذر عرض الصورة'))),
                actions:[TextButton(onPressed:()=>Navigator.pop(preview),child:const Text('إغلاق'))],
              ));
            }catch(e){if(ctx.mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر فتح الوثيقة: $e')));}
          }:null,
          trailing:IconButton(tooltip:exists?'استبدال الصورة':'رفع الصورة',icon:Icon(exists?Icons.edit:Icons.add_photo_alternate),onPressed:()async{
            await uploadEmployeeDocument(biker,entry.key);
            try{final d=await api.request('GET','/v1/restaurant/bikers/${biker['id']}/documents');docs=List<Map<String,dynamic>>.from(d['documents']);refresh((){});}catch(_){}
          }),
        ));
      }).toList())),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
    )));
  }

  Future<void> sendAlert(Map<String,dynamic> biker)async{
    final title=TextEditingController(text:'تنبيه من إدارة المطعم');
    final message=TextEditingController();
    String type='general',severity='warning';bool busy=false;String? problem;
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
      title:Text('إرسال تنبيه إلى ${biker['full_name']??biker['biker_name']??'السائق'}'),
      content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        DropdownButtonFormField<String>(value:type,decoration:const InputDecoration(labelText:'سبب التنبيه'),items:const [
          DropdownMenuItem(value:'delay',child:Text('تأخير عن الوقت المحدد')),
          DropdownMenuItem(value:'slow_speed',child:Text('سرعة منخفضة')),
          DropdownMenuItem(value:'stopped',child:Text('توقف غير معتاد')),
          DropdownMenuItem(value:'weather',child:Text('طقس ممطر / تحذير جوي')),
          DropdownMenuItem(value:'safety',child:Text('تنبيه سلامة')),
          DropdownMenuItem(value:'general',child:Text('تنبيه عام')),
        ],onChanged:(v)=>refresh(()=>type=v??type)),
        TextField(controller:title,decoration:const InputDecoration(labelText:'عنوان التنبيه')),
        TextField(controller:message,maxLines:3,decoration:const InputDecoration(labelText:'التعليمات أو التفاصيل')),
        DropdownButtonFormField<String>(value:severity,decoration:const InputDecoration(labelText:'الأهمية'),items:const [
          DropdownMenuItem(value:'info',child:Text('معلومة')),
          DropdownMenuItem(value:'warning',child:Text('تحذير')),
          DropdownMenuItem(value:'urgent',child:Text('عاجل')),
        ],onChanged:(v)=>refresh(()=>severity=v??severity)),
        if(problem!=null)Text(problem!,style:const TextStyle(color:Colors.red)),
      ])),
      actions:[TextButton(onPressed:busy?null:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:busy?null:()async{
        if(message.text.trim().length<3){refresh(()=>problem='اكتب تفاصيل التنبيه');return;}
        refresh(()=>{busy=true,problem=null});
        try{await api.request('POST','/v1/restaurant/bikers/${biker['id']}/alerts',body:{'type':type,'title':title.text.trim(),'message':message.text.trim(),'severity':severity});if(ctx.mounted)Navigator.pop(ctx,true);}
        catch(e){refresh(()=>{busy=false,problem=e.toString()});}
      },child:Text(busy?'جارٍ الإرسال...':'إرسال بصوت تنبيه'))]
    )));
    if(ok==true)await load();
  }
  Future<void> addShift()async{
    if(bikers.isEmpty){setState(()=>error='أضف مندوباً أولاً');return;}
    String bikerId=bikers.first['id'].toString();int durationDays=1;
    DateTime start=baghdadNow().add(const Duration(hours:1));TimeOfDay startTime=TimeOfDay.fromDateTime(start),endTime=TimeOfDay(hour:(start.hour+12)%24,minute:start.minute);
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,refresh)=>AlertDialog(
      shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(22)),
      title:const Row(children:[Icon(Icons.calendar_month_rounded,color:Color(0xff1769c2)),SizedBox(width:9),Text('إعداد جدول دوام المندوب')]),
      content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
       DropdownButtonFormField<String>(value:bikerId,decoration:const InputDecoration(labelText:'المندوب',prefixIcon:Icon(Icons.delivery_dining_rounded),border:OutlineInputBorder()),items:bikers.map((b)=>DropdownMenuItem(value:b['id'].toString(),child:Text(b['full_name']??'مندوب'))).toList(),onChanged:(v)=>refresh(()=>bikerId=v??bikerId)),
       const SizedBox(height:12),
       ListTile(shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)),tileColor:const Color(0xfff1f6fc),leading:const Icon(Icons.event,color:Color(0xff1769c2)),title:const Text('تاريخ بداية الجدول'),subtitle:Text(start.toString().substring(0,10)),trailing:const Icon(Icons.edit_calendar),onTap:()async{final d=await showDatePicker(context:ctx,initialDate:start,firstDate:DateTime.now(),lastDate:DateTime.now().add(const Duration(days:365)));if(d!=null)refresh(()=>start=DateTime(d.year,d.month,d.day,start.hour,start.minute));}),
       const SizedBox(height:6),
       Row(children:[
        Expanded(child:ListTile(shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)),tileColor:const Color(0xfffff3e9),leading:const Icon(Icons.login_rounded,color:Color(0xffe8751a)),title:const Text('بداية الدوام',style:TextStyle(fontSize:12)),subtitle:Text(startTime.format(ctx),style:const TextStyle(fontWeight:FontWeight.w900)),onTap:()async{final t=await showTimePicker(context:ctx,initialTime:startTime);if(t!=null)refresh(()=>startTime=t);})),
        const SizedBox(width:6),
        Expanded(child:ListTile(shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14)),tileColor:const Color(0xffedf4fc),leading:const Icon(Icons.logout_rounded,color:Color(0xff1769c2)),title:const Text('نهاية الدوام',style:TextStyle(fontSize:12)),subtitle:Text(endTime.format(ctx),style:const TextStyle(fontWeight:FontWeight.w900)),onTap:()async{final t=await showTimePicker(context:ctx,initialTime:endTime);if(t!=null)refresh(()=>endTime=t);})),
       ]),
       const SizedBox(height:10),
       DropdownButtonFormField<int>(value:durationDays,decoration:const InputDecoration(labelText:'مدة الجدول',prefixIcon:Icon(Icons.date_range_rounded),border:OutlineInputBorder()),items:const [DropdownMenuItem(value:1,child:Text('يوم واحد')),DropdownMenuItem(value:10,child:Text('10 أيام')),DropdownMenuItem(value:15,child:Text('15 يوماً')),DropdownMenuItem(value:30,child:Text('شهر – 30 يوماً'))],onChanged:(v)=>refresh(()=>durationDays=v??1)),
       const SizedBox(height:8),
       const Text('سيتم إنشاء شفت يومي للمندوب بنفس الوقت المحدد وبتوقيت بغداد. تُرسل له رسالة تحفيزية عند حلول موعد كل شفت.',style:TextStyle(fontSize:12,color:Colors.black54)),
      ])),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton.icon(onPressed:()=>Navigator.pop(ctx,true),icon:const Icon(Icons.save_rounded),label:const Text('حفظ الجدول'))],
    )));
    if(ok==true){
      final startLocal=DateTime(start.year,start.month,start.day,startTime.hour,startTime.minute);
      var endLocal=DateTime(start.year,start.month,start.day,endTime.hour,endTime.minute);
      if(!endLocal.isAfter(startLocal))endLocal=endLocal.add(const Duration(days:1));
      try{
       await api.request('POST','/v1/restaurant/shifts',body:{
        'bikerUserId':bikerId,
        'startsAt':tz.TZDateTime(baghdad,startLocal.year,startLocal.month,startLocal.day,startLocal.hour,startLocal.minute).toUtc().toIso8601String(),
        'endsAt':tz.TZDateTime(baghdad,endLocal.year,endLocal.month,endLocal.day,endLocal.hour,endLocal.minute).toUtc().toIso8601String(),
        'durationDays':durationDays,
       });
       await load();
       if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم إعداد جدول الدوام لمدة $durationDays يوم/أيام')));
      }catch(e){setState(()=>error=e.toString());}
    }
  }
  Future<void> decide(String id,bool approve)async{try{await api.request('POST','/v1/restaurant/shift-end-requests/$id/decision',body:{'decision':approve?'approve':'reject'});await load();}catch(e){setState(()=>error=e.toString());}}
  Future<void> showRouteHistory(String id,String name)async{
    DateTime to=DateTime.now();
    final baghdadToday=baghdadNow();
    DateTime from=DateTime(baghdadToday.year,baghdadToday.month,baghdadToday.day);
    List<Map<String,dynamic>> points=[];List<Map<String,dynamic>> stopDetails=[];List<Map<String,dynamic>> gpsOffEvents=[];double distance=0;int stops=0;bool busy=false;String? problem;String rangeLabel='اليوم';
    Future<void> fetch(StateSetter refresh)async{
      refresh(()=>{busy=true,problem=null});
      try{
        final uri='/v1/restaurant/bikers/$id/route-history?from=${Uri.encodeQueryComponent(from.toUtc().toIso8601String())}&to=${Uri.encodeQueryComponent(to.toUtc().toIso8601String())}';
        final d=await api.request('GET',uri);
        refresh(()=>{points=List<Map<String,dynamic>>.from(d['points']??[]),stopDetails=List<Map<String,dynamic>>.from(d['stopDetails']??[]),gpsOffEvents=List<Map<String,dynamic>>.from(d['gpsOffEvents']??[]),distance=(d['distanceKm'] as num?)?.toDouble()??0,stops=(d['stops'] as num?)?.toInt()??0,busy=false});
      }catch(e){refresh(()=>{problem=e.toString(),busy=false});}
    }
    await showDialog<void>(context:context,builder:(dialogContext)=>StatefulBuilder(builder:(ctx,refresh){
      final valid=points.where((p)=>p['latitude']!=null&&p['longitude']!=null).toList();
      final coords=valid.map((p)=>maplibre.LatLng(double.parse(p['latitude'].toString()),double.parse(p['longitude'].toString()))).toList();
      Widget chip(String label,Duration duration){final active=rangeLabel==label;return Padding(padding:const EdgeInsets.only(left:5),child:ChoiceChip(label:Text(label),selected:active,onSelected:(_){to=DateTime.now();from=to.subtract(duration);rangeLabel=label;fetch(refresh);}));}
      Widget todayChip()=>Padding(padding:const EdgeInsets.only(left:5),child:ChoiceChip(label:const Text('اليوم'),selected:rangeLabel=='اليوم',onSelected:(_){final n=baghdadNow();from=DateTime(n.year,n.month,n.day);to=DateTime.now();rangeLabel='اليوم';fetch(refresh);}));
      return AlertDialog(
        title:Text('سجل تحركات $name',style:const TextStyle(fontWeight:FontWeight.w900)),
        content:SizedBox(width:520,height:570,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          SingleChildScrollView(scrollDirection:Axis.horizontal,child:Row(children:[
            todayChip(),chip('آخر ساعة',const Duration(hours:1)),chip('آخر ساعتين',const Duration(hours:2)),
            chip('أمس',const Duration(hours:24)),chip('آخر أسبوع',const Duration(days:7)),
            ActionChip(avatar:const Icon(Icons.calendar_month,size:18),label:const Text('تاريخ محدد'),onPressed:()async{
              final selected=await showDatePicker(context:ctx,initialDate:DateTime.now().subtract(const Duration(days:1)),firstDate:DateTime(2020),lastDate:DateTime.now());
              if(selected!=null){from=DateTime(selected.year,selected.month,selected.day);to=from.add(const Duration(days:1));rangeLabel='تاريخ محدد';await fetch(refresh);}
            }),
          ])),
          const SizedBox(height:8),
          Expanded(child:ClipRRect(borderRadius:BorderRadius.circular(16),child:busy?const Center(child:CircularProgressIndicator()):problem!=null?Center(child:Text(problem!,textAlign:TextAlign.center)):coords.isEmpty?const Center(child:Text('لا توجد بيانات حركة محفوظة لهذه الفترة.')):TrackMapsRouteHistoryMap(points:coords))),
          const SizedBox(height:10),
          Row(children:[
            Expanded(child:_historyMetric('المسافة', '${distance.toStringAsFixed(2)} كم',Icons.route)),
            const SizedBox(width:6),Expanded(child:_historyMetric('التوقفات', '$stops',Icons.pause_circle_outline)),
            const SizedBox(width:6),Expanded(child:_historyMetric('النقاط', '${points.length}',Icons.location_on_outlined)),
          ]),
          const SizedBox(height:6),
          ExpansionTile(title:Text('التسلسل الزمني للمواقع (${points.length})'),children:points.reversed.take(30).map((p)=>ListTile(dense:true,leading:const Icon(Icons.location_on_outlined,size:18),title:Text('${p['latitude']}, ${p['longitude']}'),subtitle:Text(p['recorded_at']?.toString()??''))).toList()),
          ExpansionTile(title:Text('أماكن وأوقات التوقف (${stopDetails.length})'),children:stopDetails.map((p)=>ListTile(dense:true,leading:const Icon(Icons.pause_circle_outline),title:Text('${p['latitude']}, ${p['longitude']}'),subtitle:Text('${p['startedAt']} — ${p['endedAt']} · ${p['durationMinutes']} دقيقة'))).toList()),
          ExpansionTile(title:Text('سجل إيقاف GPS (${gpsOffEvents.length})'),children:gpsOffEvents.map((p)=>ListTile(dense:true,leading:const Icon(Icons.gps_off,color:Colors.red),title:Text(p['title']?.toString()??'تم إيقاف GPS'),subtitle:Text('${p['detectedAt']} · ${p['latitude']??'آخر موقع غير متاح'}, ${p['longitude']??''}'))).toList()),
          Text('الفترة: ${from.toLocal().toString().substring(0,16)} إلى ${to.toLocal().toString().substring(0,16)}',style:const TextStyle(fontSize:11,color:Colors.black54)),
        ])),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))],
      );
    }));
  }
  Widget _historyMetric(String label,String value,IconData icon)=>Container(padding:const EdgeInsets.all(9),decoration:BoxDecoration(color:const Color(0xffedf4fc),borderRadius:BorderRadius.circular(12)),child:Column(children:[Icon(icon,color:const Color(0xff1769c2)),Text(value,style:const TextStyle(fontWeight:FontWeight.w900)),Text(label,style:const TextStyle(fontSize:11))]));
  Future<void> showActivity(String id,String name)async{try{final d=await api.request('GET','/v1/restaurant/bikers/$id/activity');final rows=List<Map<String,dynamic>>.from(d['activity']);if(!mounted)return;showDialog<void>(context:context,builder:(ctx)=>AlertDialog(title:Text('سجل نشاط $name'),content:SizedBox(width:360,child:rows.isEmpty?const Text('لا يوجد نشاط مسجل بعد.'):ListView(shrinkWrap:true,children:rows.map((a)=>ListTile(dense:true,title:Text(a['event_type'].toString()),subtitle:Text(a['created_at'].toString()))).toList())),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('إغلاق'))]));}catch(e){if(mounted)setState(()=>error=e.toString());}}
  @override void dispose(){timer?.cancel();socket?.dispose();super.dispose();}
  @override
  Widget build(BuildContext context) {
    final drivers = liveDrivers;
    final managerAlerts = [
      ...connectivityAlerts.map((a) => AppAlert.fromServer(a, connection: true)),
      ...alerts.map((a) => AppAlert.fromServer(a, connection: false)),
    ];
    return ManagerShell(
      key: shellKey,
      drawer: buildPreferencesDrawer(context),
      actions: [
        IconButton(
          onPressed: () => showNotificationsDialog(
            context,
            managerAlerts.map((a) => a.toMap()).toList(),
            title: 'إشعارات المطعم',
          ),
          tooltip: 'الإشعارات',
          icon: Stack(clipBehavior: Clip.none, children: [
            const Icon(Icons.notifications_none_rounded),
            if (managerAlerts.isNotEmpty)
              Positioned(right: -4, top: -4, child: Container(
                width: 9, height: 9,
                decoration: const BoxDecoration(color: Color(0xfff47721), shape: BoxShape.circle),
              )),
          ]),
        ),
        IconButton(onPressed: load, tooltip: 'تحديث البيانات', icon: const Icon(Icons.refresh)),
        IconButton(
          onPressed:showRoadReports,
          tooltip:'بلاغات الطريق',
          icon:Stack(clipBehavior:Clip.none,children:[
            const Icon(Icons.report_problem_outlined),
            if(roadReports.any((r)=>r['status']=='new'))
              Positioned(right:-4,top:-4,child:Container(width:9,height:9,decoration:const BoxDecoration(color:Colors.red,shape:BoxShape.circle))),
          ]),
        ),
        PopupMenuButton<String>(
          tooltip: 'إجراءات الإدارة',
          onSelected: (value) {
            if (value == 'weather') checkWeather();
            if (value == 'biker') addBiker();
            if (value == 'shift') addShift();
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'weather', child: Text('الطقس')),
            PopupMenuItem(value: 'biker', child: Text('إضافة سائق')),
            PopupMenuItem(value: 'shift', child: Text('جدولة شفت')),
          ],
        ),
      ],
      pages: [
        DashboardPage(
          drivers: drivers,
          restaurantLat: restaurantLat,
          restaurantLng: restaurantLng,
          endShiftRequests: requests.length,
          shifts: shifts.length,
          mapBuilder: _managerMap,
          onRefresh: load,
          onSendAlert: (driver, message) {
            final biker = bikers.cast<Map<String, dynamic>?>().firstWhere(
              (b) => b?['phone']?.toString() == driver.info.phone ||
                  b?['phone_number']?.toString() == driver.info.phone ||
                  b?['phone_e164']?.toString() == driver.info.phone ||
                  b?['mobile']?.toString() == driver.info.phone,
              orElse: () => null,
            );
            if (biker != null) sendQuickAlert(biker, message);
          },
          onHistory: (driver) {
            final biker = bikers.cast<Map<String, dynamic>?>().firstWhere(
              (b) => b?['phone']?.toString() == driver.info.phone ||
                  b?['phone_number']?.toString() == driver.info.phone ||
                  b?['phone_e164']?.toString() == driver.info.phone ||
                  b?['mobile']?.toString() == driver.info.phone,
              orElse: () => null,
            );
            if (biker != null) showRouteHistory(biker['id'].toString(), driver.info.name);
          },
          onEndShiftRequests: () => shellKey.currentState?.goToPage(2),
          onShifts: () => shellKey.currentState?.goToPage(2),
          onOpenTrackMaps: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => Scaffold(
                appBar: AppBar(title: const Text('Track Maps • التتبع المباشر')),
                body: _managerMap(drivers),
              ),
            ),
          ),
        ),
        AlertsPage(alerts: managerAlerts),
        _ManagerShiftsPage(
          shifts: shifts,
          requests: requests,
          onDecision: decide,
        ),
        const ChatInboxPage(),
      ],
    );
  }
}

class _ManagerShiftsPage extends StatelessWidget {
  final List<Map<String, dynamic>> shifts;
  final List<Map<String, dynamic>> requests;
  final Future<void> Function(String id, bool approve) onDecision;
  const _ManagerShiftsPage({
    required this.shifts,
    required this.requests,
    required this.onDecision,
  });

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(12),
    children: [
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        const Text('جدول الشفتات', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
        Text('${shifts.length} شفت'),
      ]),
      if (shifts.isEmpty) const Card(child: Padding(
        padding: EdgeInsets.all(16), child: Text('لا توجد شفتات مجدولة حالياً.'),
      )),
      ...shifts.map((shift) => Card(child: ListTile(
        leading: const Icon(Icons.event_available, color: Color(0xff1769c2)),
        title: Text((shift['biker_name'] ?? 'سائق').toString()),
        subtitle: Text('${baghdadDisplay(shift['scheduled_start'].toString())} — ${baghdadDisplay(shift['scheduled_end'].toString())}'),
        trailing: Text((shift['status'] ?? '').toString()),
      ))),
      const SizedBox(height: 18),
      Text('طلبات إنهاء الشفت (${requests.length})',
        style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
      if (requests.isEmpty) const Card(child: Padding(
        padding: EdgeInsets.all(16), child: Text('لا توجد طلبات معلّقة.'),
      )),
      ...requests.map((request) => Card(child: ListTile(
        title: Text((request['biker_name'] ?? 'سائق').toString()),
        subtitle: Text((request['biker_note'] ?? 'طلب إنهاء الشفت').toString()),
        trailing: Wrap(children: [
          IconButton(
            tooltip: 'موافقة',
            onPressed: () => onDecision(request['id'].toString(), true),
            icon: const Icon(Icons.check_circle, color: Colors.green),
          ),
          IconButton(
            tooltip: 'رفض',
            onPressed: () => onDecision(request['id'].toString(), false),
            icon: const Icon(Icons.cancel, color: Colors.red),
          ),
        ]),
      ))),
    ],
  );
}



class ChatInboxPage extends StatefulWidget {const ChatInboxPage({super.key});@override State<ChatInboxPage> createState()=>_ChatInboxPageState();}
class _ChatInboxPageState extends State<ChatInboxPage>{
 List<Map<String,dynamic>> items=[];String? error;
 @override void initState(){super.initState();load();}
 Future<void> load()async{try{final d=await api.request('GET','/v1/chat/conversations');if(mounted)setState(()=>items=List<Map<String,dynamic>>.from(d['conversations']));}catch(e){if(mounted)setState(()=>error=e.toString());}}
 @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('المحادثات'),actions:[IconButton(onPressed:load,icon:const Icon(Icons.refresh))]),body:error!=null?Center(child:Text(error!)):items.isEmpty?const Center(child:Text('لا توجد محادثات بعد.')):ListView(children:items.map((c){final title=api.user?['role']=='biker'?c['restaurant_name']:c['biker_name'];return ListTile(leading:const CircleAvatar(child:Icon(Icons.person)),title:Text(title?.toString()??'محادثة'),subtitle:Text(c['last_message']?.toString()??'ابدأ المحادثة'),trailing:const Icon(Icons.chevron_left),onTap:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>ChatPage(conversationId:c['id'].toString(),title:title?.toString()??'محادثة',restaurantId:c['restaurant_id'].toString(),bikerUserId:c['biker_user_id'].toString()))).then((_)=>load()));}).toList()));
}
class ChatPage extends StatefulWidget {final String conversationId,title,restaurantId,bikerUserId;const ChatPage({super.key,required this.conversationId,required this.title,required this.restaurantId,required this.bikerUserId});@override State<ChatPage> createState()=>_ChatPageState();}
class _ChatPageState extends State<ChatPage>{
 final text=TextEditingController();final picker=ImagePicker();final recorder=AudioRecorder();final player=AudioPlayer();List<Map<String,dynamic>> messages=[];io.Socket? socket;String? error;bool busy=false,recording=false;String? recordPath;
 @override void initState(){super.initState();load();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('chat:message',(d){if(d is Map&&mounted){final m=Map<String,dynamic>.from(d);if(!messages.any((x)=>x['id']==m['id']))setState(()=>messages=[...messages,m]);}});}
 Future<void> load()async{try{final d=await api.request('GET','/v1/chat/conversations/'+widget.conversationId+'/messages');if(mounted)setState(()=>messages=List<Map<String,dynamic>>.from(d['messages']));}catch(e){if(mounted)setState(()=>error=e.toString());}}
 Future<void> uploadMedia(Uint8List bytes,String mime,String type)async{
  setState(()=>busy=true);
  try{
   final up=await api.request('POST','/v1/storage/upload-url',body:{'purpose':'message_media','restaurantId':widget.restaurantId,'bikerUserId':widget.bikerUserId,'contentType':mime,'sizeBytes':bytes.length});
   final response=await http.put(Uri.parse(up['uploadUrl']),headers:{'Content-Type':mime},body:bytes);
   if(response.statusCode<200||response.statusCode>=300)throw Exception('media_upload_failed');
   final d=await api.request('POST','/v1/chat/conversations/'+widget.conversationId+'/messages',body:{'type':type,'mediaPath':up['path']});
   final m=Map<String,dynamic>.from(d['message']);if(mounted)setState(()=>messages=[...messages,m]);
  }catch(e){if(mounted)setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}
 }
 Future<void> pickImage()async{if(api.user?['role']=='biker')return;final file=await picker.pickImage(source:ImageSource.gallery,imageQuality:82,maxWidth:1600);if(file==null)return;final bytes=await file.readAsBytes();final name=file.name.toLowerCase();final mime=name.endsWith('.png')?'image/png':name.endsWith('.webp')?'image/webp':'image/jpeg';await uploadMedia(bytes,mime,'image');}
 Future<void> toggleRecording()async{
  if(api.user?['role']=='biker')return;
  if(!recording){try{if(!await recorder.hasPermission()){setState(()=>error='يجب السماح باستخدام الميكروفون');return;}final dir=await getTemporaryDirectory();recordPath=dir.path+'/track-'+DateTime.now().millisecondsSinceEpoch.toString()+'.m4a';await recorder.start(const RecordConfig(encoder:AudioEncoder.aacLc),path:recordPath!);setState(()=>recording=true);}catch(e){setState(()=>error=e.toString());}}
  else{try{final path=await recorder.stop();setState(()=>recording=false);if(path!=null){final bytes=await File(path).readAsBytes();await uploadMedia(bytes,'audio/mp4','audio');}}catch(e){setState(()=>{recording=false,error=e.toString()});}}
 }
 Future<void> playAudio(String path)async{try{final d=await api.request('POST','/v1/storage/download-url',body:{'path':path});await player.play(UrlSource(d['signedUrl']));}catch(e){if(mounted)setState(()=>error=e.toString());}}
 Future<void> send()async{final value=text.text.trim();if(value.isEmpty||busy)return;text.clear();setState(()=>busy=true);try{final d=await api.request('POST','/v1/chat/conversations/'+widget.conversationId+'/messages',body:{'type':'text','body':value});final m=Map<String,dynamic>.from(d['message']);if(mounted&&!messages.any((x)=>x['id']==m['id']))setState(()=>messages=[...messages,m]);}catch(e){if(mounted)setState(()=>error=e.toString());}finally{if(mounted)setState(()=>busy=false);}}
 @override void dispose(){socket?.dispose();recorder.dispose();player.dispose();text.dispose();super.dispose();}
 @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:Text(widget.title)),body:Column(children:[if(error!=null)Text(error!,style:const TextStyle(color:Colors.red)),Expanded(child:ListView(padding:const EdgeInsets.all(12),children:messages.map((m){final mine=m['sender_user_id']==api.user?['id'];return Align(alignment:mine?Alignment.centerRight:Alignment.centerLeft,child:Container(margin:const EdgeInsets.symmetric(vertical:4),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:mine?const Color(0xffe1f2e8):const Color(0xffedf2f8),borderRadius:BorderRadius.circular(14)),child:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[m['message_type']=='text'?Text(m['body']??''):m['message_type']=='image'?FutureBuilder<Map<String,dynamic>>(future:api.request('POST','/v1/storage/download-url',body:{'path':m['media_path']}),builder:(ctx,s)=>s.hasData?Image.network(s.data!['signedUrl'],width:210):const Text('تحميل الصورة...')):TextButton.icon(onPressed:()=>playAudio(m['media_path'].toString()),icon:const Icon(Icons.play_circle),label:const Text('تشغيل التسجيل')),Text(m['read_at']!=null?'تمت القراءة':m['delivered_at']!=null?'تم التسليم':'',style:const TextStyle(fontSize:10,color:Colors.black54))])));}).toList())),SafeArea(child:Padding(padding:const EdgeInsets.all(8),child:Row(children:[if(api.user?['role']!='biker')IconButton(onPressed:busy?null:pickImage,icon:const Icon(Icons.image)),if(api.user?['role']!='biker')IconButton(onPressed:busy?null:toggleRecording,color:recording?Colors.red:null,icon:Icon(recording?Icons.stop_circle:Icons.mic)),Expanded(child:TextField(controller:text,decoration:const InputDecoration(hintText:'اكتب رسالة...',border:OutlineInputBorder(),isDense:true),onSubmitted:(_)=>send())),IconButton(onPressed:busy?null:send,icon:const Icon(Icons.send))])))]));
}

class BikerPage extends StatefulWidget {const BikerPage({super.key});@override State<BikerPage> createState()=>_BikerPageState();}
class _BikerPageState extends State<BikerPage> with WidgetsBindingObserver{
  final MapController mapController=MapController();
  int selectedTab=0;
  Map<String,dynamic>? shift;Map<String,dynamic>? profile;List<Map<String,dynamic>> alerts=[];String trafficState='unknown';StreamSubscription<Position>? gps;StreamSubscription<Position>? localGps;StreamSubscription<ServiceStatus>? locationServiceStatus;io.Socket? socket;String message='';bool busy=false;Timer? connectivityTimer;DateTime? lastGpsSuccess;bool gpsConnected=false;bool gpsFixAvailable=false;Position? currentPosition;
  @override void initState(){super.initState();WidgetsBinding.instance.addObserver(this);socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('biker:alert',(data){if(data is Map){final alert=Map<String,dynamic>.from(data);if(mounted){setState(()=>alerts=[alert,...alerts.where((a)=>a['id']!=alert['id'])]);showDriverWarningBanner(title:(alert['title']??'تحذير من مدير المطعم').toString(),body:(alert['message']??'').toString(),id:alert['id']?.toString());}}});socket!.on('shift:end_decision',(data){if(data is Map&&data['decision']=='approved'){gps?.cancel();gps=null;}loadProfile();loadShift();});socket!.on('shift:due',(_)=>loadShift());socket!.on('shift:expired',(_){gps?.cancel();gps=null;loadShift();});locationServiceStatus=Geolocator.getServiceStatusStream().listen((status){if(status==ServiceStatus.disabled){gps?.cancel();gps=null;localGps?.cancel();localGps=null;gpsFixAvailable=false;if(mounted)setState(()=>{gpsConnected=false,message='تم إيقاف خدمة GPS؛ جارٍ إبلاغ الإدارة.'});sendConnectivityStatus(gpsEnabled:false);}else{sendConnectivityStatus(gpsEnabled:true);if(shift!=null&&['active','end_requested'].contains(shift!['status'])&&gps==null)beginGps();else if((shift==null||!['active','end_requested'].contains(shift!['status']))&&localGps==null)_startLocalGps();}},onError:(_)=>sendConnectivityStatus());loadShift();loadProfile();connectivityTimer=Timer.periodic(const Duration(seconds:10),(_)=>sendConnectivityStatus());}
  Future<void> loadShift()async{try{final d=await api.request('GET','/v1/biker/shift');final a=await api.request('GET','/v1/biker/alerts');if(mounted)setState(()=>{shift=d['shift'],alerts=List<Map<String,dynamic>>.from(a['alerts'])});if(d['shift']!=null&&['active','end_requested'].contains(d['shift']['status'])){if(gps==null)await beginGps();}else{await _startLocalGps();}}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> sendConnectivityStatus({bool? gpsEnabled})async{
    if(shift==null||!['active','end_requested'].contains(shift!['status']))return;
    try{final enabled=gpsEnabled??await Geolocator.isLocationServiceEnabled();await api.request('POST','/v1/biker/connectivity',body:{'gpsEnabled':enabled});}catch(_){}
  }
  @override void didChangeAppLifecycleState(AppLifecycleState state){if(state==AppLifecycleState.resumed){sendConnectivityStatus();if(shift!=null&&['active','end_requested'].contains(shift!['status'])&&gps==null)beginGps();else if((shift==null||!['active','end_requested'].contains(shift!['status']))&&localGps==null)_startLocalGps();}}
  Future<void> loadProfile()async{try{final d=await api.request('GET','/v1/biker/profile');if(mounted)setState(()=>profile=Map<String,dynamic>.from(d['profile']));}catch(_){}}
  Future<void> editProfile()async{final photo=TextEditingController(text:profile?['photo_url']??'');final plate=TextEditingController(text:profile?['plate_number']??'');final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('الملف الشخصي'),content:Column(mainAxisSize:MainAxisSize.min,children:[TextField(controller:photo,decoration:const InputDecoration(labelText:'رابط الصورة الشخصية (HTTPS)')),TextField(controller:plate,decoration:const InputDecoration(labelText:'رقم لوحة المركبة'))]),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('حفظ'))]));if(ok==true){try{final d=await api.request('POST','/v1/biker/profile',body:{'photoUrl':photo.text.trim().isEmpty?null:photo.text.trim(),'plateNumber':plate.text.trim().isEmpty?null:plate.text.trim()});if(mounted)setState(()=>profile=Map<String,dynamic>.from(d['profile']));}catch(e){if(mounted)setState(()=>message=e.toString());}}}
  Future<void> start()async{if(shift==null)return;try{await api.request('POST','/v1/biker/shifts/${shift!['id']}/start');await loadShift();}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> queueOfflineLocation(Position p)async{
    try{
      final raw=await secureStore.read(key:'track_pending_locations');
      final pending=raw==null||raw.isEmpty?<Map<String,dynamic>>[]:List<Map<String,dynamic>>.from((jsonDecode(raw) as List).map((v)=>Map<String,dynamic>.from(v)));
      pending.add({'latitude':p.latitude,'longitude':p.longitude,'speedKmh':(p.speed*3.6).clamp(0,300),'heading':p.heading,'accuracyM':p.accuracy,'queuedAt':DateTime.now().toIso8601String()});
      if(pending.length>500)pending.removeRange(0,pending.length-500);
      await secureStore.write(key:'track_pending_locations',value:jsonEncode(pending));
    }catch(_){}
  }
  Future<void> flushOfflineLocations()async{
    try{
      final raw=await secureStore.read(key:'track_pending_locations');
      if(raw==null||raw.isEmpty)return;
      final pending=List<Map<String,dynamic>>.from((jsonDecode(raw) as List).map((v)=>Map<String,dynamic>.from(v)));
      var sent=0;
      for(final point in pending){
        final body=Map<String,dynamic>.from(point)..remove('queuedAt');
        try{await api.request('POST','/v1/biker/location',body:body);sent++;}catch(_){break;}
      }
      final remaining=pending.skip(sent).toList();
      await secureStore.write(key:'track_pending_locations',value:jsonEncode(remaining));
    }catch(_){}
  }
  Future<void> _startLocalGps()async{
    if(localGps!=null||gps!=null)return;
    try{
      if(!await Geolocator.isLocationServiceEnabled()){
        if(mounted)setState(()=>{gpsFixAvailable=false,message='فعّل خدمة الموقع GPS لعرض موقعك على الخريطة.'});
        return;
      }
      var permission=await Geolocator.checkPermission();
      if(permission==LocationPermission.denied)permission=await Geolocator.requestPermission();
      if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever){
        if(mounted)setState(()=>message='اسمح للتطبيق بالوصول إلى الموقع لعرض موقعك على الخريطة.');
        return;
      }
      final first=await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high));
      if(!mounted)return;
      setState(()=>{currentPosition=first,gpsFixAvailable=true});
      localGps=Geolocator.getPositionStream(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high,distanceFilter:0)).listen((p){
        if(mounted)setState(()=>{currentPosition=p,gpsFixAvailable=true});
      },onError:(e){if(mounted)setState(()=>{gpsFixAvailable=false,message='تعذر قراءة GPS: $e'});});
    }catch(e){if(mounted)setState(()=>{gpsFixAvailable=false,message='تعذر تحديد موقعك: $e'});}
  }
  Future<void> beginGps()async{
    if(!await Geolocator.isLocationServiceEnabled()){
      await sendConnectivityStatus();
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
      if(mounted)await _startLocalGps();
      return;
    }
    localGps?.cancel();localGps=null;
    gps?.cancel();
    final LocationSettings settings=defaultTargetPlatform==TargetPlatform.android
      ? AndroidSettings(
          accuracy:LocationAccuracy.high,
          distanceFilter:0,
          intervalDuration:const Duration(seconds:1),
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
        await flushOfflineLocations();
        final gpsReply=await api.request('POST','/v1/biker/location',body:{
          'latitude':p.latitude,'longitude':p.longitude,
          'speedKmh':(p.speed*3.6).clamp(0,300),
          'heading':p.heading,'accuracyM':p.accuracy
        });
        final live=Map<String,dynamic>.from(gpsReply['location']??{});
        if(mounted)setState(()=>{lastGpsSuccess=DateTime.now(),gpsConnected=true,gpsFixAvailable=true,currentPosition=p,trafficState=(live['traffic_state']??'unknown').toString(),message='تم إرسال الموقع إلى الخادم بنجاح.'});
      }catch(e){
        await queueOfflineLocation(p);
        if(mounted)setState(()=>{gpsConnected=false,gpsFixAvailable=true,currentPosition=p,message='تم حفظ الموقع مؤقتاً؛ سيُرسل عند عودة الاتصال.'});
      }
    },onError:(e){if(mounted)setState(()=>message='تعذر قراءة GPS: $e');});
    await sendConnectivityStatus();
    if(mounted)setState(()=>message='التتبع المباشر يعمل.');
  }
  Future<void> acknowledgeAlert(String id)async{try{await api.request('POST','/v1/biker/alerts/$id/acknowledge');if(mounted)setState(()=>alerts=alerts.map((a)=>a['id']==id?{...a,'acknowledged_at':DateTime.now().toIso8601String()}:a).toList());}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> requestEnd()async{if(shift==null)return;setState(()=>busy=true);try{await api.request('POST','/v1/biker/shifts/${shift!['id']}/end-request',body:{});setState(()=>message='تم إرسال طلب إنهاء الشفت، انتظر موافقة المدير.');await loadShift();}catch(e){setState(()=>message=e.toString());}finally{setState(()=>busy=false);}}
  @override void dispose(){WidgetsBinding.instance.removeObserver(this);connectivityTimer?.cancel();locationServiceStatus?.cancel();gps?.cancel();localGps?.cancel();socket?.dispose();super.dispose();}
  String shiftStatusLabel(String status)=>switch(status){'scheduled'=>'مجدول','awaiting_start'=>'بانتظار البدء','active'=>'نشط','end_requested'=>'طلب إنهاء الشفت','completed'=>'مكتمل','cancelled'=>'ملغي',_=>status};

  Widget _buildHomePage(){
    final active=shift!=null&&['active','end_requested'].contains(shift!['status']);
    final photo=(profile?['photo_url']??'').toString();
    final photoOk=photo.startsWith('https://');
    final unread=alerts.where((a)=>a['acknowledged_at']==null).toList();
    unread.sort((a,b)=>(b['created_at']??'').toString().compareTo((a['created_at']??'').toString()));
    final latestUnread=unread.isEmpty?null:unread.first;
    final speed=currentPosition==null?null:currentPosition!.speed*3.6;
    final motion=motionStatusFor(state:trafficState,speedKmh:speed);
    return RefreshIndicator(
      onRefresh:()async{await loadProfile();await loadShift();},
      child:ListView(
        padding:const EdgeInsets.fromLTRB(16,14,16,28),
        children:[
          Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
            const Text('موقعك على الخريطة',style:TextStyle(fontSize:20,fontWeight:FontWeight.w900,color:Color(0xff103b2e))),
            TextButton.icon(onPressed:active?beginGps:_startLocalGps,icon:const Icon(Icons.my_location_rounded),label:const Text('تحديث GPS')),
          ]),
          Container(
            height:310,
            clipBehavior:Clip.antiAlias,
            decoration:BoxDecoration(color:const Color(0xffe4ece7),borderRadius:BorderRadius.circular(25),border:Border.all(color:const Color(0xffd6e3dc)),boxShadow:const [BoxShadow(color:Color(0x120b3529),blurRadius:16,offset:Offset(0,6))]),
            child:Stack(children:[
              TrackMapsLiveMap(drivers:currentPosition==null?[]:[
                TrackMapLiveDriver(
                  id:'self',name:(profile?['full_name']??api.user?['full_name']??'السائق').toString(),
                  latitude:currentPosition!.latitude,longitude:currentPosition!.longitude,
                  status:motion.label,speedKmh:speed??0,heading:currentPosition!.heading,
                  color:motion.color,avatarUrl:photoOk?photo:null,
                ),
              ]),
              Positioned(top:12,left:12,child:Container(
                padding:const EdgeInsets.symmetric(horizontal:12,vertical:8),
                decoration:BoxDecoration(color:const Color(0xff0b3529).withOpacity(.94),borderRadius:BorderRadius.circular(30)),
                child:Row(mainAxisSize:MainAxisSize.min,children:[
                  Icon(gpsFixAvailable?Icons.gps_fixed_rounded:Icons.gps_not_fixed_rounded,color:gpsFixAvailable?const Color(0xff65d49a):const Color(0xffffb36b),size:17),
                  const SizedBox(width:6),
                  Text(gpsFixAvailable?'GPS متصل':'بانتظار GPS',style:const TextStyle(color:Colors.white,fontSize:12,fontWeight:FontWeight.w800)),
                ]),
              )),
              if(currentPosition==null)Positioned.fill(child:IgnorePointer(child:Center(child:Container(
                padding:const EdgeInsets.symmetric(horizontal:14,vertical:10),
                decoration:BoxDecoration(color:Colors.white.withOpacity(.92),borderRadius:BorderRadius.circular(14)),
                child:const Text('فعّل الموقع لعرض موقعك الحالي',style:TextStyle(color:Color(0xff203b30),fontWeight:FontWeight.w700)),
              )))),
            ]),
          ),
          const SizedBox(height:13),
          SizedBox(
            height:56,
            child:FilledButton.icon(
              onPressed:()=>setState(()=>selectedTab=1),
              icon:const Icon(Icons.navigation_rounded,size:23),
              label:const Text('ابدأ الملاحة',style:TextStyle(fontSize:17,fontWeight:FontWeight.w900)),
              style:FilledButton.styleFrom(backgroundColor:const Color(0xffe8751a),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(17))),
            ),
          ),
          const SizedBox(height:12),
          SizedBox(height:52,child:OutlinedButton.icon(
            onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const DriverRoadReportPage())),
            icon:const Icon(Icons.report_problem_outlined),
            label:const Text('إبلاغ الإدارة عن مشكلة في الطريق',style:TextStyle(fontWeight:FontWeight.w900)),
            style:OutlinedButton.styleFrom(foregroundColor:const Color(0xff8a3b12),side:const BorderSide(color:Color(0xffffc58a)),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16))),
          )),
          const SizedBox(height:14),
          Container(
            padding:const EdgeInsets.all(16),
            decoration:BoxDecoration(
              color:const Color(0xff0b3529),
              borderRadius:BorderRadius.circular(22),
              gradient:const LinearGradient(begin:Alignment.centerLeft,end:Alignment.centerRight,colors:[Color(0xff0b3529),Color(0xff14543e)]),
              boxShadow:const [BoxShadow(color:Color(0x1c0b3529),blurRadius:14,offset:Offset(0,5))],
            ),
            child:Column(children:[
              Row(children:[
                CircleAvatar(radius:27,backgroundColor:Colors.white,backgroundImage:photoOk?NetworkImage(photo):null,child:photoOk?null:const Icon(Icons.person_rounded,color:Color(0xffa84b12),size:30)),
                const SizedBox(width:12),
                Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                  const Text('السائق',style:TextStyle(color:Color(0xffc5d9cf),fontSize:12)),
                  Text(profile?['full_name']??api.user?['full_name']??'السائق',maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontSize:19,fontWeight:FontWeight.w900)),
                  Text(shift?['restaurant_name']??'حساب السائق',style:const TextStyle(color:Color(0xffc5d9cf),fontSize:12)),
                ])),
              ]),
              const Padding(padding:EdgeInsets.symmetric(vertical:13),child:Divider(color:Color(0x557ca995),height:1)),
              Row(children:[
                Expanded(child:_homeInfo(Icons.schedule_rounded,'الشفت',shift==null?'لا يوجد شفت':shiftStatusLabel(shift!['status'].toString()))),
                Container(width:1,height:42,color:const Color(0x557ca995)),
                Expanded(child:_homeInfo(Icons.gps_fixed_rounded,'GPS',gpsFixAvailable?'متصل':'غير متصل',valueColor:gpsFixAvailable?const Color(0xff75e0a5):const Color(0xffffbf83))),
                Container(width:1,height:42,color:const Color(0x557ca995)),
                Expanded(child:_homeInfo(Icons.speed_rounded,'الحركة',speed==null?'—':'${speed.toStringAsFixed(0)} كم/س')),
              ]),
              if(shift!=null)...[
                const SizedBox(height:12),
                Align(alignment:Alignment.centerRight,child:Text('من ${baghdadDisplay(shift!['scheduled_start'])} إلى ${baghdadDisplay(shift!['scheduled_end'])}',style:const TextStyle(color:Color(0xffe4eee9),fontSize:12))),
                if(shift!['status']=='awaiting_start')Padding(padding:const EdgeInsets.only(top:10),child:FilledButton(onPressed:start,child:const Text('بدء الشفت'))),
                if(shift!['status']=='scheduled')const Padding(padding:EdgeInsets.only(top:8),child:Align(alignment:Alignment.centerRight,child:Text('ينتظر موعد بداية الشفت',style:TextStyle(color:Color(0xffe4eee9),fontSize:12)))),
                if(shift!['status']=='active')Padding(padding:const EdgeInsets.only(top:10),child:Row(children:[
                  Expanded(child:OutlinedButton(onPressed:beginGps,style:OutlinedButton.styleFrom(foregroundColor:Colors.white,side:const BorderSide(color:Color(0xffa9c9b8))),child:const Text('إعادة تفعيل GPS'))),
                  const SizedBox(width:8),
                  Expanded(child:FilledButton(onPressed:busy?null:requestEnd,child:const Text('طلب إنهاء الشفت'))),
                ])),
                if(shift!['status']=='end_requested')const Padding(padding:EdgeInsets.only(top:8),child:Align(alignment:Alignment.centerRight,child:Text('طلب إنهاء الشفت بانتظار موافقة المدير',style:TextStyle(color:Color(0xffe4eee9),fontSize:12)))),
              ],
            ]),
          ),
          if(message.isNotEmpty)Padding(padding:const EdgeInsets.only(top:10),child:Text(message,style:const TextStyle(color:Color(0xff34443b),fontWeight:FontWeight.w600))),
          if(latestUnread!=null)...[
            const SizedBox(height:18),
            const Text('آخر تنبيه غير مقروء',style:TextStyle(fontSize:18,fontWeight:FontWeight.w900,color:Color(0xff103b2e))),
            Card(
              color:const Color(0xfffff0df),
              elevation:0,
              shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18),side:const BorderSide(color:Color(0xffffd5b0))),
              child:ListTile(
                leading:const CircleAvatar(backgroundColor:Color(0xffffdfc4),child:Icon(Icons.notifications_active_rounded,color:Color(0xffc85a16))),
                title:Text((latestUnread['title']??'تنبيه من الإدارة').toString(),style:const TextStyle(color:Color(0xff552b12),fontWeight:FontWeight.w900)),
                subtitle:Text((latestUnread['message']??'').toString(),style:const TextStyle(color:Color(0xff69442e))),
                trailing:IconButton(tooltip:'تم الاطلاع',onPressed:()=>acknowledgeAlert(latestUnread['id'].toString()),icon:const Icon(Icons.check_circle_outline,color:Color(0xffa84b12))),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _homeInfo(IconData icon,String label,String value,{Color valueColor=Colors.white})=>Padding(
    padding:const EdgeInsets.symmetric(horizontal:5),
    child:Column(children:[
      Icon(icon,color:const Color(0xffffbd78),size:19),
      const SizedBox(height:5),
      Text(value,textAlign:TextAlign.center,maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(color:valueColor,fontWeight:FontWeight.w900,fontSize:13)),
      Text(label,style:const TextStyle(color:Color(0xffc5d9cf),fontSize:11)),
    ]),
  );

  Widget _buildMapTab()=>const TrackMapsPrototypePage();

  Widget _buildMessagesTab()=>const ChatInboxPage();

  Widget _buildAlertsTab(){
    final ordered=List<Map<String,dynamic>>.from(alerts);
    ordered.sort((a,b)=>(b['created_at']??'').toString().compareTo((a['created_at']??'').toString()));
    return ListView(
      padding:const EdgeInsets.all(16),
      children:[
        const Text('التنبيهات',style:TextStyle(fontSize:22,fontWeight:FontWeight.w900,color:Color(0xff103b2e))),
        const SizedBox(height:10),
        if(ordered.isEmpty)const Center(child:Padding(padding:EdgeInsets.all(30),child:Text('لا توجد تنبيهات حالياً',style:TextStyle(color:Color(0xff52645b))))),
        ...ordered.map((a)=>Card(
          color:a['acknowledged_at']==null?const Color(0xfffff0df):Colors.white,
          child:ListTile(
            leading:Icon(a['severity']=='urgent'?Icons.warning_rounded:Icons.notifications_active_rounded,color:a['severity']=='urgent'?Colors.red:const Color(0xffd76a1c)),
            title:Text((a['title']??'تنبيه').toString(),style:const TextStyle(color:Color(0xff173b2f),fontWeight:FontWeight.w800)),
            subtitle:Text((a['message']??'').toString(),style:const TextStyle(color:Color(0xff52645b))),
            trailing:a['acknowledged_at']==null?TextButton(onPressed:()=>acknowledgeAlert(a['id'].toString()),child:const Text('تم الاطلاع')):const Icon(Icons.check_circle,color:Colors.green),
          ),
        )),
      ],
    );
  }

  Widget _buildAccountTab(){
    final photo=(profile?['photo_url']??'').toString();
    final photoOk=photo.startsWith('https://');
    return ListView(padding:const EdgeInsets.all(16),children:[
      const Text('الحساب',style:TextStyle(fontSize:22,fontWeight:FontWeight.w900,color:Color(0xff103b2e))),
      const SizedBox(height:14),
      Card(child:ListTile(
        leading:CircleAvatar(radius:28,backgroundImage:photoOk?NetworkImage(photo):null,child:photoOk?null:const Icon(Icons.person)),
        title:Text(profile?['full_name']??api.user?['full_name']??'السائق',style:const TextStyle(fontWeight:FontWeight.w900)),
        subtitle:Text(profile?['phone']??api.user?['username']??'حساب السائق'),
        trailing:IconButton(onPressed:editProfile,icon:const Icon(Icons.edit_outlined)),
      )),
      Card(child:Column(children:[
        ListTile(leading:const Icon(Icons.person_outline),title:const Text('تعديل الملف الشخصي'),onTap:editProfile),
        const Divider(height:1),
        ListTile(leading:const Icon(Icons.lock_outline),title:const Text('تغيير كلمة المرور'),onTap:()=>showChangePasswordDialog(context)),
        const Divider(height:1),
        ListTile(leading:const Icon(Icons.settings_outlined),title:const Text('إعدادات التطبيق'),onTap:()=>showAppSettings(context)),
        const Divider(height:1),
        Builder(builder:(drawerContext)=>ListTile(leading:const Icon(Icons.tune_rounded),title:const Text('المظهر واللغة'),onTap:()=>Scaffold.of(drawerContext).openDrawer())),
        const Divider(height:1),
        ListTile(leading:const Icon(Icons.logout_rounded,color:Colors.red),title:const Text('تسجيل الخروج',style:TextStyle(color:Colors.red)),onTap:()async{await clearSession();if(mounted)Navigator.of(context).pushAndRemoveUntil(MaterialPageRoute(builder:(_)=>const LoginPage()),(route)=>false);}),
      ])),
    ]);
  }

  Widget _buildSelectedTab()=>IndexedStack(
    index:selectedTab,
    children:[_buildHomePage(),_buildMapTab(),_buildMessagesTab(),_buildAlertsTab(),_buildAccountTab()],
  );
  @override Widget build(BuildContext context){
    final unreadCount=alerts.where((a)=>a['acknowledged_at']==null).length;
    return Scaffold(
      backgroundColor:const Color(0xfffff8f2),
      drawer:buildPreferencesDrawer(context),
      appBar:AppBar(
        leading:Builder(builder:(ctx)=>IconButton(icon:const Icon(Icons.menu_rounded),onPressed:()=>Scaffold.of(ctx).openDrawer())),
        title:const Text('Track Biker'),
        actions:[
          IconButton(onPressed:()=>setState(()=>selectedTab=3),tooltip:'التنبيهات',icon:Stack(clipBehavior:Clip.none,children:[
            const Icon(Icons.notifications_none_rounded),
            if(unreadCount>0)Positioned(right:-4,top:-4,child:Container(width:9,height:9,decoration:const BoxDecoration(color:Color(0xffff9a42),shape:BoxShape.circle))),
          ])),
        ],
      ),
      body:_buildSelectedTab(),
      bottomNavigationBar:NavigationBar(
        height:72,
        selectedIndex:selectedTab,
        onDestinationSelected:(index)=>setState(()=>selectedTab=index),
        destinations:[
          const NavigationDestination(icon:Icon(Icons.home_outlined),selectedIcon:Icon(Icons.home_rounded),label:'الرئيسية'),
          const NavigationDestination(icon:Icon(Icons.map_outlined),selectedIcon:Icon(Icons.map_rounded),label:'الخريطة'),
          const NavigationDestination(icon:Icon(Icons.chat_bubble_outline_rounded),selectedIcon:Icon(Icons.chat_bubble_rounded),label:'الرسائل'),
          NavigationDestination(icon:Badge(isLabelVisible:unreadCount>0,label:Text(unreadCount>9?'9+':'$unreadCount'),child:const Icon(Icons.notifications_none_rounded)),selectedIcon:Badge(isLabelVisible:unreadCount>0,label:Text(unreadCount>9?'9+':'$unreadCount'),child:const Icon(Icons.notifications_rounded)),label:'التنبيهات'),
          const NavigationDestination(icon:Icon(Icons.person_outline_rounded),selectedIcon:Icon(Icons.person_rounded),label:'الحساب'),
        ],
      ),
    );
  }
}

class DriverRoadReportPage extends StatefulWidget {
  const DriverRoadReportPage({super.key});
  @override State<DriverRoadReportPage> createState()=>_DriverRoadReportPageState();
}
class _DriverRoadReportPageState extends State<DriverRoadReportPage> {
  final picker=ImagePicker();
  final description=TextEditingController();
  String type='traffic';
  XFile? image;
  Position? position;
  bool locating=false,submitting=false;
  String? error;
  static const types=<String,String>{
    'traffic':'ازدحام مروري','accident':'حادث','road_closed':'طريق مغلق',
    'checkpoint':'سيطرة أو نقطة تفتيش','obstacle':'عائق على الطريق','other':'أخرى',
  };
  @override void initState(){super.initState();_locate();}
  Future<void> _locate() async {
    setState(()=>locating=true);
    try {
      if(!await Geolocator.isLocationServiceEnabled()) throw Exception('فعّل خدمة GPS أولاً.');
      var permission=await Geolocator.checkPermission();
      if(permission==LocationPermission.denied) permission=await Geolocator.requestPermission();
      if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever) throw Exception('اسمح للتطبيق بالوصول إلى الموقع لإرفاق موقع البلاغ.');
      final p=await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high,timeLimit:Duration(seconds:20)));
      if(mounted)setState(()=>{position=p,error=null});
    } catch(e) { if(mounted)setState(()=>error=e.toString()); }
    finally { if(mounted)setState(()=>locating=false); }
  }
  Future<void> _pickImage() async {
    try { final selected=await picker.pickImage(source:ImageSource.gallery,imageQuality:78,maxWidth:1440); if(selected!=null&&mounted)setState(()=>image=selected); }
    catch(e) { if(mounted)setState(()=>error='تعذر اختيار الصورة: $e'); }
  }
  Future<String?> _uploadImage() async {
    if(image==null)return null;
    final bytes=await image!.readAsBytes();
    if(bytes.length>8*1024*1024)throw Exception('حجم الصورة أكبر من 8 ميغابايت.');
    final lower=image!.name.toLowerCase();
    final mime=lower.endsWith('.png')?'image/png':lower.endsWith('.webp')?'image/webp':'image/jpeg';
    final up=await api.request('POST','/v1/storage/upload-url',body:{'purpose':'biker_road_report','contentType':mime,'sizeBytes':bytes.length});
    final response=await http.put(Uri.parse(up['uploadUrl'].toString()),headers:{'Content-Type':mime},body:bytes);
    if(response.statusCode<200||response.statusCode>=300)throw Exception('فشل رفع صورة البلاغ (${response.statusCode}).');
    return up['path'].toString();
  }
  Future<void> _submit() async {
    if(position==null){await _locate();if(position==null)return;}
    setState(()=>{submitting=true,error=null});
    try {
      final imagePath=await _uploadImage();
      await api.request('POST','/v1/biker/road-reports',body:{
        'type':type,'description':description.text.trim(),
        'latitude':position!.latitude,'longitude':position!.longitude,'imagePath':imagePath,
      });
      if(!mounted)return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إرسال البلاغ إلى إدارة مطعمك.')));
      Navigator.pop(context,true);
    } catch(e) { if(mounted)setState(()=>error=e.toString()); }
    finally { if(mounted)setState(()=>submitting=false); }
  }
  @override void dispose(){description.dispose();super.dispose();}
  @override Widget build(BuildContext context)=>Scaffold(
    appBar:AppBar(title:const Text('بلاغ طريق جديد')),
    body:ListView(padding:const EdgeInsets.all(16),children:[
      Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:const Color(0xfffff1df),borderRadius:BorderRadius.circular(16)),child:const Row(children:[
        Icon(Icons.info_outline,color:Color(0xffa84b12)),SizedBox(width:9),
        Expanded(child:Text('سيصل البلاغ إلى إدارة مطعمك مع موقعك الحالي. أرسل البلاغ عند الحاجة وبشكل آمن.',style:TextStyle(color:Color(0xff70421f),fontWeight:FontWeight.w600))),
      ])),
      const SizedBox(height:18),
      const Text('نوع البلاغ',style:TextStyle(fontWeight:FontWeight.w900,fontSize:16)),
      const SizedBox(height:8),
      ...types.entries.map((entry)=>RadioListTile<String>(
        value:entry.key,groupValue:type,title:Text(entry.value),
        onChanged:submitting?null:(v)=>setState(()=>type=v??type),dense:true,contentPadding:EdgeInsets.zero,
        activeColor:const Color(0xffd76a1c),
      )),
      const SizedBox(height:10),
      TextField(controller:description,maxLines:4,maxLength:1000,decoration:const InputDecoration(labelText:'تفاصيل إضافية (اختياري)',hintText:'صف المشكلة أو اتجاه الطريق...',border:OutlineInputBorder())),
      const SizedBox(height:12),
      OutlinedButton.icon(onPressed:submitting?null:_pickImage,icon:const Icon(Icons.add_a_photo_outlined),label:Text(image==null?'إرفاق صورة (اختياري)':'تغيير الصورة: ${image!.name}')),
      if(image!=null)Padding(padding:const EdgeInsets.only(top:8),child:ClipRRect(borderRadius:BorderRadius.circular(14),child:Image.file(File(image!.path),height:180,fit:BoxFit.cover))),
      const SizedBox(height:16),
      Card(child:ListTile(
        leading:Icon(locating?Icons.gps_not_fixed:Icons.location_on,color:position==null?Colors.orange:Colors.green),
        title:Text(locating?'جارٍ تحديد موقعك...':position==null?'لم يتم تحديد الموقع':'تم تحديد موقع البلاغ'),
        subtitle:Text(position==null?'اضغط لتحديث الموقع':'${position!.latitude.toStringAsFixed(6)}, ${position!.longitude.toStringAsFixed(6)}'),
        trailing:IconButton(onPressed:locating?null:_locate,icon:const Icon(Icons.refresh)),
      )),
      if(error!=null)Padding(padding:const EdgeInsets.only(top:10),child:Text(error!,style:const TextStyle(color:Colors.red,fontWeight:FontWeight.w700))),
      const SizedBox(height:16),
      SizedBox(height:52,child:FilledButton.icon(
        onPressed:submitting||locating?null:_submit,
        icon:submitting?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2,color:Colors.white)):const Icon(Icons.send_rounded),
        label:Text(submitting?'جارٍ إرسال البلاغ...':'إرسال البلاغ'),
        style:FilledButton.styleFrom(backgroundColor:const Color(0xff0b3529),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15))),
      )),
    ]),
  );
}

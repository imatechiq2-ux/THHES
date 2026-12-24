import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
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
 tzdata.initializeTimeZones();
 appThemeMode.value=(await secureStore.read(key:'track_theme_mode'))=='dark'?ThemeMode.dark:ThemeMode.light;
 appLocale.value=(await secureStore.read(key:'track_locale'))=='en'?const Locale('en'):const Locale('ar');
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
 runApp(const TrackApp());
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
          colorScheme:ColorScheme.fromSeed(seedColor:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),brightness:Brightness.light,surface:Colors.white),
          appBarTheme:AppBarTheme(backgroundColor:appMode=='driver'?const Color(0xff21160f):const Color(0xff082d63),foregroundColor:Colors.white,elevation:0,centerTitle:false,titleTextStyle:const TextStyle(fontSize:18,fontWeight:FontWeight.w800,color:Colors.white)),
          cardTheme:CardThemeData(color:Colors.white,elevation:1,shadowColor:const Color(0x160b2545),margin:const EdgeInsets.symmetric(vertical:6,horizontal:2),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18),side:const BorderSide(color:Color(0xffe7edf3)))),
          inputDecorationTheme:InputDecorationTheme(filled:true,fillColor:Colors.white,contentPadding:const EdgeInsets.symmetric(horizontal:16,vertical:15),border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:Color(0xffd8e2ec))),enabledBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:const BorderSide(color:Color(0xffd8e2ec))),focusedBorder:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide(color:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),width:2))),
          filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(backgroundColor:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),foregroundColor:Colors.white,minimumSize:const Size(48,52),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15)),textStyle:const TextStyle(fontWeight:FontWeight.w800,fontSize:15))),
          navigationBarTheme:NavigationBarThemeData(backgroundColor:Colors.white,indicatorColor:appMode=='driver'?const Color(0xffffeadb):const Color(0xffdcecff),labelTextStyle:WidgetStateProperty.resolveWith((s)=>TextStyle(fontWeight:s.contains(WidgetState.selected)?FontWeight.w800:FontWeight.w500,fontSize:11))),
        ),
        darkTheme:ThemeData(
          useMaterial3:true,brightness:Brightness.dark,
          colorScheme:ColorScheme.fromSeed(seedColor:appMode=='driver'?const Color(0xffF47721):const Color(0xff0879df),brightness:Brightness.dark),
          scaffoldBackgroundColor:const Color(0xff101820),
          appBarTheme:AppBarTheme(backgroundColor:appMode=='driver'?const Color(0xff062c1a):const Color(0xff101f35),foregroundColor:Colors.white),
          cardTheme:CardThemeData(color:const Color(0xff1b2732),elevation:1,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18))),
        ),
        builder:(context,child)=>Stack(children:[
          child??const SizedBox.shrink(),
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

  final MapController mapController=MapController();
  final GlobalKey<ManagerShellState> shellKey = GlobalKey<ManagerShellState>();
  double? restaurantLat, restaurantLng;
  String _lastMapFitKey = '';
  List<Map<String,dynamic>> locations=[];List<Map<String,dynamic>> requests=[];List<Map<String,dynamic>> bikers=[];List<Map<String,dynamic>> shifts=[];List<Map<String,dynamic>> alerts=[];List<Map<String,dynamic>> connectivityAlerts=[];List<Map<String,dynamic>> reports=[];Timer? timer;io.Socket? socket;String? error;
  @override void initState(){super.initState();load();loadRestaurantLocation();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('biker:location',(data){if(data is Map){final incoming=Map<String,dynamic>.from(data);Map<String,dynamic>? biker;for(final item in bikers){if(item['id']==incoming['biker_user_id']){biker=item;break;}}final name=(incoming['biker_name']??incoming['full_name']??biker?['full_name']??'سائق').toString();incoming['biker_name']=name.isEmpty?'سائق':name;incoming['photo_url']??=biker?['photo_url'];if(mounted)setState(()=>locations=[...locations.where((x)=>x['biker_user_id']!=incoming['biker_user_id']),incoming]);}else{load();}});socket!.on('shift:end_request',(_)=>load());timer=Timer.periodic(const Duration(seconds:15),(_)=>load());}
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
          _lastMapFitKey = '';
        });
      }
    } catch (_) {
      // The API returns 409 when the restaurant has no saved location.
      // Keep the dashboard usable without inventing a restaurant marker.
    }
  }

  List<LiveDriver> get liveDrivers {
    final result = <LiveDriver>[];
    for (final location in locations) {
      final id = location['biker_user_id']?.toString();
      Map<String, dynamic>? biker;
      for (final candidate in bikers) {
        if (candidate['id']?.toString() == id) {
          biker = candidate;
          break;
        }
      }
      final rawLat = location['latitude'];
      final rawLng = location['longitude'];
      if (biker == null || rawLat == null || rawLng == null) continue;
      result.add(LiveDriver(
        info: _driverForBiker(biker),
        lat: (rawLat as num).toDouble(),
        lng: (rawLng as num).toDouble(),
      ));
    }
    return result;
  }

  String get managerMapTiles => mapboxAccessToken.isNotEmpty
      ? 'https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/256/{z}/{x}/{y}?access_token=$mapboxAccessToken'
      : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';

  Widget _managerMap(List<LiveDriver> drivers) {
    final coordinates = <LatLng>[
      for (final driver in drivers) LatLng(driver.lat, driver.lng),
      if (restaurantLat != null && restaurantLng != null)
        LatLng(restaurantLat!, restaurantLng!),
    ];
    final fitKey = coordinates.map((p) => '${p.latitude.toStringAsFixed(5)},${p.longitude.toStringAsFixed(5)}').join('|');
    if (fitKey.isNotEmpty && fitKey != _lastMapFitKey) {
      _lastMapFitKey = fitKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || coordinates.isEmpty) return;
        if (coordinates.length == 1) {
          mapController.move(coordinates.first, 16);
        } else {
          mapController.fitCamera(CameraFit.coordinates(
            coordinates: coordinates,
            padding: const EdgeInsets.all(48),
            maxZoom: 16,
          ));
        }
      });
    }
    final fallback = restaurantLat != null && restaurantLng != null
        ? LatLng(restaurantLat!, restaurantLng!)
        : const LatLng(33.3152, 44.3661);
    return FlutterMap(
      mapController: mapController,
      options: MapOptions(
        initialCenter: coordinates.isNotEmpty ? coordinates.first : fallback,
        initialZoom: 15,
        interactionOptions: const InteractionOptions(flags: InteractiveFlag.all),
      ),
      children: [
        TileLayer(urlTemplate: managerMapTiles, userAgentPackageName: 'com.track_biker.manager', maxZoom: 19),
        MarkerLayer(markers: [
          for (final driver in drivers)
            Marker(
              point: LatLng(driver.lat, driver.lng),
              width: 130,
              height: 82,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    border: Border.all(color: driver.color, width: 3),
                    boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 5)],
                  ),
                  child: Icon(Icons.delivery_dining_rounded, color: driver.color, size: 24),
                ),
                const SizedBox(height: 3),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
                  child: Text(driver.info.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800)),
                ),
              ]),
            ),
          if (restaurantLat != null && restaurantLng != null)
            Marker(
              point: LatLng(restaurantLat!, restaurantLng!),
              width: 120,
              height: 76,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.store_mall_directory_rounded, color: Color(0xff1769c2), size: 34),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
                  child: const Text('المطعم', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900)),
                ),
              ]),
            ),
        ]),
        RichAttributionWidget(attributions: [
          TextSourceAttribution(mapboxAccessToken.isNotEmpty ? '© Mapbox © OpenStreetMap' : '© OpenStreetMap', onTap: () {}),
        ]),
      ],
    );
  }

  Future<void> load()async{try{final a=await api.request('GET','/v1/restaurant/live-locations');final b=await api.request('GET','/v1/restaurant/shift-end-requests');final c=await api.request('GET','/v1/restaurant/bikers');final d=await api.request('GET','/v1/restaurant/shifts');final e=await api.request('GET','/v1/restaurant/alerts');final f=await api.request('GET','/v1/restaurant/reports/shifts');final g=await api.request('GET','/v1/restaurant/connectivity-alerts');if(mounted)setState(()=>{connectivityAlerts=List<Map<String,dynamic>>.from(g['alerts']),locations=List<Map<String,dynamic>>.from(a['locations']).map((loc){Map<String,dynamic>? matched;for(final candidate in List<Map<String,dynamic>>.from(c['bikers'])){if(candidate['id']==loc['biker_user_id']){matched=candidate;break;}}return {...loc,'photo_url':loc['photo_url']??matched?['photo_url']};}).toList(),requests=List<Map<String,dynamic>>.from(b['requests']),bikers=List<Map<String,dynamic>>.from(c['bikers']),shifts=List<Map<String,dynamic>>.from(d['shifts']),alerts=List<Map<String,dynamic>>.from(e['alerts']),reports=List<Map<String,dynamic>>.from(f['reports']),error=null});}catch(e){if(mounted)setState(()=>error=e.toString());}}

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
      await api.request('POST','/v1/restaurant/bikers/${biker['id']}/documents',body:{'documentType':documentType,'storagePath':up['path']});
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
          subtitle:Text(exists?'تم رفع الوثيقة':'لم يتم رفعها بعد'),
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
    DateTime to=DateTime.now(),from=to.subtract(const Duration(hours:1));
    List<Map<String,dynamic>> points=[];double distance=0;int stops=0;bool busy=false;String? problem;String rangeLabel='آخر ساعة';
    Future<void> fetch(StateSetter refresh)async{
      refresh(()=>{busy=true,problem=null});
      try{
        final uri='/v1/restaurant/bikers/$id/route-history?from=${Uri.encodeQueryComponent(from.toUtc().toIso8601String())}&to=${Uri.encodeQueryComponent(to.toUtc().toIso8601String())}';
        final d=await api.request('GET',uri);
        refresh(()=>{points=List<Map<String,dynamic>>.from(d['points']??[]),distance=(d['distanceKm'] as num?)?.toDouble()??0,stops=(d['stops'] as num?)?.toInt()??0,busy=false});
      }catch(e){refresh(()=>{problem=e.toString(),busy=false});}
    }
    await showDialog<void>(context:context,builder:(dialogContext)=>StatefulBuilder(builder:(ctx,refresh){
      final valid=points.where((p)=>p['latitude']!=null&&p['longitude']!=null).toList();
      final coords=valid.map((p)=>LatLng(double.parse(p['latitude'].toString()),double.parse(p['longitude'].toString()))).toList();
      final center=coords.isEmpty?const LatLng(33.3152,44.3661):coords[coords.length~/2];
      final tiles=mapboxAccessToken.isNotEmpty?'https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/256/{z}/{x}/{y}?access_token=$mapboxAccessToken':'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
      Widget chip(String label,Duration duration){final active=rangeLabel==label;return Padding(padding:const EdgeInsets.only(left:5),child:ChoiceChip(label:Text(label),selected:active,onSelected:(_){to=DateTime.now();from=to.subtract(duration);rangeLabel=label;fetch(refresh);}));}
      return AlertDialog(
        title:Text('سجل تحركات $name',style:const TextStyle(fontWeight:FontWeight.w900)),
        content:SizedBox(width:520,height:570,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          SingleChildScrollView(scrollDirection:Axis.horizontal,child:Row(children:[
            chip('آخر ساعة',const Duration(hours:1)),chip('آخر ساعتين',const Duration(hours:2)),
            chip('أمس',const Duration(hours:24)),chip('آخر أسبوع',const Duration(days:7)),
            ActionChip(avatar:const Icon(Icons.calendar_month,size:18),label:const Text('تاريخ محدد'),onPressed:()async{
              final selected=await showDatePicker(context:ctx,initialDate:DateTime.now().subtract(const Duration(days:1)),firstDate:DateTime(2020),lastDate:DateTime.now());
              if(selected!=null){from=DateTime(selected.year,selected.month,selected.day);to=from.add(const Duration(days:1));rangeLabel='تاريخ محدد';await fetch(refresh);}
            }),
          ])),
          const SizedBox(height:8),
          Expanded(child:ClipRRect(borderRadius:BorderRadius.circular(16),child:busy?const Center(child:CircularProgressIndicator()):problem!=null?Center(child:Text(problem!,textAlign:TextAlign.center)):coords.isEmpty?const Center(child:Text('لا توجد بيانات حركة محفوظة لهذه الفترة.')):FlutterMap(
            options:MapOptions(initialCenter:center,initialZoom:13),
            children:[
              TileLayer(urlTemplate:tiles,userAgentPackageName:'com.track.biker'),
              if(coords.length>1)PolylineLayer(polylines:[Polyline(points:coords,color:const Color(0xff1769c2),strokeWidth:5)]),
              MarkerLayer(markers:[
                if(coords.isNotEmpty)Marker(point:coords.first,width:38,height:38,child:const Icon(Icons.play_circle_fill,color:Colors.green,size:34)),
                if(coords.length>1)Marker(point:coords.last,width:38,height:38,child:const Icon(Icons.flag_circle,color:Colors.red,size:34)),
              ]),
            ],
          ))),
          const SizedBox(height:10),
          Row(children:[
            Expanded(child:_historyMetric('المسافة', '${distance.toStringAsFixed(2)} كم',Icons.route)),
            const SizedBox(width:6),Expanded(child:_historyMetric('التوقفات', '$stops',Icons.pause_circle_outline)),
            const SizedBox(width:6),Expanded(child:_historyMetric('النقاط', '${points.length}',Icons.location_on_outlined)),
          ]),
          const SizedBox(height:6),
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
                  b?['mobile']?.toString() == driver.info.phone,
              orElse: () => null,
            );
            if (biker != null) sendQuickAlert(biker, message);
          },
          onHistory: (driver) {
            final biker = bikers.cast<Map<String, dynamic>?>().firstWhere(
              (b) => b?['phone']?.toString() == driver.info.phone ||
                  b?['phone_number']?.toString() == driver.info.phone ||
                  b?['mobile']?.toString() == driver.info.phone,
              orElse: () => null,
            );
            if (biker != null) showRouteHistory(biker['id'].toString(), driver.info.name);
          },
          onEndShiftRequests: () => shellKey.currentState?.goToPage(2),
          onShifts: () => shellKey.currentState?.goToPage(2),
          onOpenTrackMaps: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const TrackMapsPrototypePage()),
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

    final points=locations.where((x)=>x['latitude']!=null&&x['longitude']!=null).toList();
    final center=points.isNotEmpty
      ? LatLng(double.parse(points.first['latitude'].toString()),double.parse(points.first['longitude'].toString()))
      : const LatLng(33.3152,44.3661);
    final mapTiles=mapboxAccessToken.isNotEmpty
      ? 'https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/256/{z}/{x}/{y}?access_token=$mapboxAccessToken'
      : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
    Widget avatar(Map<String,dynamic> data,{double radius=24}) {
      final raw=(data['photo_url']??'').toString();
      final url=raw.startsWith('https://')?raw:null;
      return CircleAvatar(
        radius:radius,
        backgroundColor:const Color(0xffe5f2eb),
        backgroundImage:url==null?null:NetworkImage(url),
        child:url==null?const Icon(Icons.delivery_dining_rounded,color:Color(0xffa84b12)):null,
      );
    }
    return Scaffold(
      backgroundColor:const Color(0xfff3f7f4),
      drawer:buildPreferencesDrawer(context),
      appBar:AppBar(
        leading:Builder(builder:(ctx)=>IconButton(icon:const Icon(Icons.menu),tooltip:'القائمة',onPressed:()=>Scaffold.of(ctx).openDrawer())),
        backgroundColor:const Color(0xff082b55),foregroundColor:Colors.white,
        title:const Text('Track Manager • المطعم',style:TextStyle(fontWeight:FontWeight.bold)),
        actions:[
          IconButton(onPressed:()=>showNotificationsDialog(context,[...connectivityAlerts.map((a)=>AppAlert.fromServer(a,connection:true)),...alerts.map((a)=>AppAlert.fromServer(a,connection:false))].map((a)=>a.toMap()).toList(),title:'إشعارات المطعم'),tooltip:'الإشعارات',icon:Stack(clipBehavior:Clip.none,children:[const Icon(Icons.notifications_none_rounded),if(connectivityAlerts.isNotEmpty||alerts.isNotEmpty)Positioned(right:-4,top:-4,child:Container(width:9,height:9,decoration:const BoxDecoration(color:Color(0xfff47721),shape:BoxShape.circle)))])),
          IconButton(onPressed:load,tooltip:'تحديث البيانات',icon:const Icon(Icons.refresh)),
          PopupMenuButton<String>(
            tooltip: 'إجراءات الإدارة',
            onSelected:(v){
              if(v=='weather')checkWeather();
              if(v=='biker')addBiker();
              if(v=='shift')addShift();
            },
            itemBuilder:(_)=>const [
              PopupMenuItem(value:'weather',child:Text('الطقس')),
              PopupMenuItem(value:'biker',child:Text('إضافة سائق')),
              PopupMenuItem(value:'shift',child:Text('جدولة شفت')),
            ],
          ),
        ],
      ),
      body:RefreshIndicator(
        onRefresh:load,
        child:ListView(
          padding:const EdgeInsets.fromLTRB(16,14,16,28),
          children:[
            Container(
              padding:const EdgeInsets.all(20),
              decoration:BoxDecoration(
                gradient:const LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,colors:[Color(0xff0b3d2e),Color(0xffa84b12)]),
                borderRadius:BorderRadius.circular(24),
                boxShadow:const [BoxShadow(color:Color(0x220b3d2e),blurRadius:18,offset:Offset(0,8))],
              ),
              child:Row(children:[
                const Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                  Text('مساحة عملك',style:TextStyle(color:Colors.white70,fontSize:13)),
                  SizedBox(height:7),
                  Text('إدارة المطعم',style:TextStyle(color:Colors.white,fontSize:25,fontWeight:FontWeight.w900)),
                  SizedBox(height:5),
                  Text('تابع حركة السائقين وحالة الشفتات مباشرة',style:TextStyle(color:Colors.white70,fontSize:13)),
                ])),
                Container(width:62,height:62,decoration:BoxDecoration(color:Colors.white.withOpacity(.15),borderRadius:BorderRadius.circular(19)),child:const Icon(Icons.storefront_rounded,color:Color(0xffffd36a),size:34)),
              ]),
            ),
            const SizedBox(height:14),
            Row(children:[
              Expanded(child:_managerStat('سائقون على الخريطة','${points.length}',Icons.delivery_dining_rounded)),
              const SizedBox(width:8),
              Expanded(child:_managerStat('طلبات إنهاء الشفت','${requests.length}',Icons.assignment_turned_in_rounded)),
              const SizedBox(width:8),
              Expanded(child:_managerStat('الشفتات','${shifts.length}',Icons.schedule_rounded)),
            ]),
            const SizedBox(height:8),
            Row(children:[
              Expanded(child:_managerStat('متصلون الآن','${connectedCount(driverModels)}',Icons.wifi_rounded)),
              const Spacer(flex:2),
            ]),
            if(error!=null)Container(margin:const EdgeInsets.only(top:10),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:const Color(0xffffeeee),borderRadius:BorderRadius.circular(12)),child:Text(error!,style:const TextStyle(color:Colors.red))),
            const SizedBox(height:22),
            Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
              const Text('التتبع المباشر',style:TextStyle(fontSize:21,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
              TextButton.icon(onPressed:load,icon:const Icon(Icons.refresh),label:const Text('تحديث')),
            ]),
            SizedBox(
              width:double.infinity,
              child:FilledButton.tonalIcon(
                onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const TrackMapsPrototypePage())),
                icon:const Icon(Icons.explore_rounded),
                label:const Text('تجربة Track Maps الجديدة'),
              ),
            ),
            Container(
              height:330,
              clipBehavior:Clip.antiAlias,
              decoration:BoxDecoration(color:const Color(0xffe5ece8),borderRadius:BorderRadius.circular(22),border:Border.all(color:const Color(0xffdce7e0))),
              child:Stack(children:[
                FlutterMap(
                mapController:mapController,
                options:MapOptions(initialCenter:center,initialZoom:points.isEmpty?11:14,interactionOptions:const InteractionOptions(flags:InteractiveFlag.all)),
                children:[
                  TileLayer(
                    urlTemplate:mapTiles,
                    userAgentPackageName:'com.track_biker.managerbiker',
                    maxZoom:19,
                  ),
                  MarkerLayer(markers:points.map((p){
                    final point=LatLng(double.parse(p['latitude'].toString()),double.parse(p['longitude'].toString()));
                    final speed=readSpeedKmh(p['speed_kmh']);
                    final motion=motionStatusFor(state:(p['traffic_state']??p['movement_state'])?.toString(),speedKmh:speed,stale:isLocationStale(p['recorded_at']));
                    return Marker(point:point,width:148,height:108,child:Column(mainAxisSize:MainAxisSize.min,children:[
                      Container(padding:const EdgeInsets.all(2),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(30),border:Border.all(color:motion.color,width:3),boxShadow:const [BoxShadow(color:Color(0x33000000),blurRadius:5)]),child:avatar(p,radius:19)),
                      const SizedBox(height:3),
                      Container(padding:const EdgeInsets.symmetric(horizontal:7,vertical:3),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(8),boxShadow:const [BoxShadow(color:Color(0x22000000),blurRadius:4)]),child:Text((p['biker_name']??p['full_name']??'سائق').toString(),maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(fontSize:11,fontWeight:FontWeight.w800))),
                      const SizedBox(height:2),
                      Container(padding:const EdgeInsets.symmetric(horizontal:7,vertical:3),decoration:BoxDecoration(color:motion.color,borderRadius:BorderRadius.circular(9),boxShadow:const [BoxShadow(color:Color(0x22000000),blurRadius:3)]),child:Row(mainAxisSize:MainAxisSize.min,children:[
                        Icon(motion.icon,color:Colors.white,size:12),const SizedBox(width:3),
                        Text(motion.code=='stopped'?'متوقف':motion.code=='congested'?'ازدحام':motion.code=='slow'?'بطيء':motion.code=='stale'?'قديم':motion.code=='moving'?'يتحرك':'GPS',style:const TextStyle(color:Colors.white,fontSize:10,fontWeight:FontWeight.w900)),
                        const SizedBox(width:5),Text(speed==null?'—':'${speed.toStringAsFixed(0)}',style:const TextStyle(color:Colors.white,fontSize:10,fontWeight:FontWeight.w900)),
                      ])),
                    ]));
                  }).toList()),
                  RichAttributionWidget(attributions:[TextSourceAttribution(mapboxAccessToken.isNotEmpty?'© Mapbox © OpenStreetMap':'© OpenStreetMap',onTap:()=>{} )]),
                ],
              ),
                Positioned(right:12,bottom:12,child:FloatingActionButton.small(heroTag:'manager-map-center',onPressed:()=>mapController.move(center,points.isEmpty?11:14),tooltip:'توسيط الخريطة على السائقين',child:const Icon(Icons.my_location_rounded))),
              ]),
            ),
            const Padding(padding:EdgeInsets.only(top:7),child:Text('تظهر أسماء الشوارع والطرق. الحالة والسرعة تقدير من GPS، ويظهر الازدحام المحتمل عند استمرار السرعة المنخفضة 45 ثانية.',style:TextStyle(fontSize:11,color:Colors.black54))),
            const SizedBox(height:20),
            Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
              const Text('السائقون المباشرون',style:TextStyle(fontSize:20,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
              Text('${points.length} متصل',style:const TextStyle(color:Color(0xffa84b12),fontWeight:FontWeight.bold)),
            ]),
            if(points.isEmpty)const Card(child:Padding(padding:EdgeInsets.all(18),child:Text('لا توجد مواقع مباشرة حالياً. تأكد من أن السائق بدأ الشفت وفعّل GPS.'))),
            ...points.map((p)=>Card(
              color:Colors.white,elevation:0,margin:const EdgeInsets.symmetric(vertical:6),
              shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18),side:const BorderSide(color:Color(0xffe1eae4))),
              child:Padding(padding:const EdgeInsets.all(12),child:Row(children:[
                avatar(p,radius:27),
                const SizedBox(width:12),
                Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                  Text((p['biker_name']??p['full_name']??'سائق').toString(),style:const TextStyle(fontWeight:FontWeight.w900,fontSize:16)),
                  const SizedBox(height:4),
                  Builder(builder:(context){
                    final speed=readSpeedKmh(p['speed_kmh']);
                    final motion=motionStatusFor(state:(p['traffic_state']??p['movement_state'])?.toString(),speedKmh:speed,stale:isLocationStale(p['recorded_at']));
                    return Row(children:[
                      Icon(motion.icon,color:motion.color,size:18),const SizedBox(width:5),
                      Expanded(child:Text(motion.label,style:TextStyle(color:motion.color,fontWeight:FontWeight.w900,fontSize:12))),
                      Container(padding:const EdgeInsets.symmetric(horizontal:9,vertical:5),decoration:BoxDecoration(color:motion.color.withOpacity(.12),borderRadius:BorderRadius.circular(10)),child:Row(mainAxisSize:MainAxisSize.min,children:[Icon(Icons.speed_rounded,color:motion.color,size:15),const SizedBox(width:4),Text(speed==null?'—':'${speed.toStringAsFixed(0)} كم/س',style:TextStyle(color:motion.color,fontWeight:FontWeight.w900,fontSize:12))])),
                    ]);
                  }),
                  Text('آخر تحديث: ${(p['recorded_at']??'').toString().length>=16?(p['recorded_at']).toString().substring(11,16):'—'}',style:const TextStyle(color:Colors.black45,fontSize:11)),
                ])),
                IconButton(tooltip:'سجل النشاط',onPressed:()=>showActivity(p['biker_user_id'].toString(),(p['biker_name']??'سائق').toString()),icon:const Icon(Icons.history,color:Color(0xff1769c2))),
                IconButton(tooltip:'إرسال تنبيه',onPressed:()=>sendAlert({'id':p['biker_user_id'],'biker_name':p['biker_name']??p['full_name']??'السائق'}),icon:const Icon(Icons.notifications_active_outlined,color:Color(0xff1769c2))),
              ])),
            )),
            const SizedBox(height:18),
            const Text('السائقون',style:TextStyle(fontSize:20,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            ...bikers.map((b){
              final model = _driverForBiker(b);
              return InkWell(
                onTap:()=>showRouteHistory(b['id'].toString(),(b['full_name']??'سائق').toString()),
                child:DriverCard(
                  driver:model,
                  onSendAlert:(message)=>sendQuickAlert(b,message),
                  actions:Wrap(spacing:0,children:[
                    IconButton(tooltip:'ملف الوثائق',onPressed:()=>showEmployeeDocuments(b),icon:const Icon(Icons.folder_shared_outlined,color:Color(0xff1769c2))),
                    IconButton(tooltip:'محادثة',onPressed:()=>startChat(b),icon:const Icon(Icons.chat,color:Color(0xff1769c2))),
                  ]),
                ),
              );
            }),
            const SizedBox(height:18),
            const Text('سجل التنبيهات',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            const Padding(padding:EdgeInsets.only(top:12,bottom:5),child:Text('تنبيهات الاتصال وGPS',style:TextStyle(fontWeight:FontWeight.w900,fontSize:16))),
            ...connectivityAlerts.take(12).map((a)=>Card(child:ListTile(leading:Icon(a['state']=='gps_off'?Icons.gps_off_rounded:a['state']=='internet_lost'?Icons.wifi_off_rounded:Icons.wifi_rounded,color:a['state']=='gps_off'||a['state']=='internet_lost'?Colors.red:Colors.green),title:Text('${a['biker_name']}: ${a['title']}'),subtitle:Text('${a['message']}\n${a['detected_at']}'),isThreeLine:true))),
            ...alerts.take(8).map((a)=>Card(child:ListTile(leading:Icon(a['severity']=='urgent'?Icons.warning_rounded:Icons.notifications_active_rounded,color:a['severity']=='urgent'?Colors.red:Colors.orange),title:Text('${a['biker_name']}: ${a['title']}'),subtitle:Text(a['message']),trailing:Text(a['acknowledged_at']==null?'بانتظار الاطلاع':'تم الاطلاع')))),
            const SizedBox(height:18),
            const Text('جدول الشفتات',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            ...shifts.take(12).map((sh)=>Card(color:Colors.white,elevation:0,child:ListTile(leading:const Icon(Icons.event_available,color:Color(0xffa84b12)),title:Text(sh['biker_name']??'سائق'),subtitle:Text('${baghdadDisplay(sh['scheduled_start'])} — ${baghdadDisplay(sh['scheduled_end'])}'),trailing:Text(sh['status'])))),
            const SizedBox(height:18),
            const Text('تقارير ساعات العمل',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            ...reports.map((r)=>Card(color:Colors.white,child:ListTile(leading:const Icon(Icons.query_stats,color:Color(0xff1769c2)),title:Text(r['biker_name']??'سائق'),subtitle:Text('عدد الشفتات: ${r['shifts_count']} • ساعات العمل: ${r['worked_hours']}'),trailing:Text('منتهية: ${r['ended_shifts']}')))),
            const SizedBox(height:18),
            const Text('طلبات إنهاء الشفت',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            if(requests.isEmpty)const Card(child:Padding(padding:EdgeInsets.all(16),child:Text('لا توجد طلبات معلّقة.'))),
            ...requests.map((r)=>Card(color:Colors.white,elevation:0,child:ListTile(title:Text(r['biker_name']??'سائق'),subtitle:Text(r['biker_note']??'طلب إنهاء الشفت'),trailing:Wrap(children:[
              IconButton(onPressed:()=>decide(r['id'],true),icon:const Icon(Icons.check_circle,color:Colors.green)),
              IconButton(onPressed:()=>decide(r['id'],false),icon:const Icon(Icons.cancel,color:Colors.red)),
            ])))),
          ],
        ),
      ),
    );
  }
}
Widget _managerStat(String title,String value,IconData icon)=>Container(padding:const EdgeInsets.symmetric(horizontal:9,vertical:13),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(15),border:Border.all(color:const Color(0xffdce8f7))),child:Column(children:[Icon(icon,color:const Color(0xff1769c2)),const SizedBox(height:5),Text(value,style:const TextStyle(fontSize:21,fontWeight:FontWeight.bold)),Text(title,textAlign:TextAlign.center,style:const TextStyle(fontSize:10,color:Colors.black54))]));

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
class _BikerPageState extends State<BikerPage>{
  final MapController mapController=MapController();
  Map<String,dynamic>? shift;Map<String,dynamic>? profile;List<Map<String,dynamic>> alerts=[];String trafficState='unknown';StreamSubscription<Position>? gps;io.Socket? socket;String message='';bool busy=false;Timer? connectivityTimer;DateTime? lastGpsSuccess;bool gpsConnected=false;Position? currentPosition;
  @override void initState(){super.initState();socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':api.token}).enableAutoConnect().build());socket!.on('biker:alert',(data){if(data is Map){final alert=Map<String,dynamic>.from(data);if(mounted){setState(()=>alerts=[alert,...alerts.where((a)=>a['id']!=alert['id'])]);showDriverWarningBanner(title:(alert['title']??'تحذير من مدير المطعم').toString(),body:(alert['message']??'').toString(),id:alert['id']?.toString());}}});socket!.on('shift:end_decision',(data){if(data is Map&&data['decision']=='approved'){gps?.cancel();}loadProfile();loadShift();});socket!.on('shift:due',(_)=>loadShift());socket!.on('shift:expired',(_){gps?.cancel();gps=null;loadShift();});loadShift();loadProfile();connectivityTimer=Timer.periodic(const Duration(seconds:30),(_)=>sendConnectivityStatus());}
  Future<void> loadShift()async{try{final d=await api.request('GET','/v1/biker/shift');final a=await api.request('GET','/v1/biker/alerts');if(mounted)setState(()=>{shift=d['shift'],alerts=List<Map<String,dynamic>>.from(a['alerts'])});if(d['shift']!=null&&['active','end_requested'].contains(d['shift']['status'])&&gps==null){await beginGps();}}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> sendConnectivityStatus()async{
    if(shift==null||!['active','end_requested'].contains(shift!['status']))return;
    try{final enabled=await Geolocator.isLocationServiceEnabled();await api.request('POST','/v1/biker/connectivity',body:{'gpsEnabled':enabled});}catch(_){}
  }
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
      return;
    }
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
        if(mounted)setState(()=>{lastGpsSuccess=DateTime.now(),gpsConnected=true,currentPosition=p,trafficState=(live['traffic_state']??'unknown').toString(),message='تم إرسال الموقع إلى الخادم بنجاح.'});
      }catch(e){
        await queueOfflineLocation(p);
        if(mounted)setState(()=>{gpsConnected=false,message='تم حفظ الموقع مؤقتاً؛ سيُرسل عند عودة الاتصال.'});
      }
    },onError:(e){if(mounted)setState(()=>message='تعذر قراءة GPS: $e');});
    await sendConnectivityStatus();
    if(mounted)setState(()=>message='التتبع المباشر يعمل.');
  }
  Future<void> acknowledgeAlert(String id)async{try{await api.request('POST','/v1/biker/alerts/$id/acknowledge');if(mounted)setState(()=>alerts=alerts.map((a)=>a['id']==id?{...a,'acknowledged_at':DateTime.now().toIso8601String()}:a).toList());}catch(e){if(mounted)setState(()=>message=e.toString());}}
  Future<void> requestEnd()async{if(shift==null)return;setState(()=>busy=true);try{await api.request('POST','/v1/biker/shifts/${shift!['id']}/end-request',body:{});setState(()=>message='تم إرسال طلب إنهاء الشفت، انتظر موافقة المدير.');await loadShift();}catch(e){setState(()=>message=e.toString());}finally{setState(()=>busy=false);}}
  @override void dispose(){connectivityTimer?.cancel();gps?.cancel();socket?.dispose();super.dispose();}
  @override Widget build(BuildContext context){
    final active=shift!=null&&['active','end_requested'].contains(shift!['status']);
    final photo=(profile?['photo_url']??'').toString();
    final photoOk=photo.startsWith('https://');
    final driverSpeedKmh=currentPosition==null?null:currentPosition!.speed*3.6;
    final driverMotion=motionStatusFor(state:trafficState,speedKmh:driverSpeedKmh);
    final mapTiles=mapboxAccessToken.isNotEmpty
      ? 'https://api.mapbox.com/styles/v1/mapbox/streets-v12/tiles/256/{z}/{x}/{y}?access_token=$mapboxAccessToken'
      : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
    return Scaffold(
      backgroundColor:const Color(0xfffff8f3),
      drawer:buildPreferencesDrawer(context),
      appBar:AppBar(
        leading:Builder(builder:(ctx)=>IconButton(icon:const Icon(Icons.menu),onPressed:()=>Scaffold.of(ctx).openDrawer())),
        title:const Text('Track Biker'),
        actions:[
          IconButton(onPressed:()=>showNotificationsDialog(context,alerts.map((a)=>AppAlert.fromServer(a,connection:false)).map((a)=>a.toMap()).toList(),title:'إشعاراتي'),tooltip:'الإشعارات',icon:Stack(clipBehavior:Clip.none,children:[const Icon(Icons.notifications_none_rounded),if(alerts.isNotEmpty)Positioned(right:-4,top:-4,child:Container(width:9,height:9,decoration:const BoxDecoration(color:Color(0xfff47721),shape:BoxShape.circle)))])),
          IconButton(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const ChatInboxPage())),tooltip:'المحادثات',icon:const Icon(Icons.chat_bubble_outline)),
          IconButton(onPressed:editProfile,tooltip:'الملف الشخصي',icon:const Icon(Icons.account_circle_outlined)),
          IconButton(onPressed:()=>showAppSettings(context),tooltip:'الإعدادات',icon:const Icon(Icons.settings)),
        ],
      ),
      body:RefreshIndicator(
        onRefresh:()async{await loadProfile();await loadShift();},
        child:ListView(padding:const EdgeInsets.fromLTRB(16,16,16,28),children:[
          Container(
            padding:const EdgeInsets.all(20),
            decoration:BoxDecoration(gradient:const LinearGradient(colors:[Color(0xff21160f),Color(0xffe86c16)]),borderRadius:BorderRadius.circular(23)),
            child:Row(children:[
              CircleAvatar(radius:31,backgroundColor:Colors.white,backgroundImage:photoOk?NetworkImage(photo):null,child:photoOk?null:const Icon(Icons.person,color:Color(0xffa84b12),size:34)),
              const SizedBox(width:13),
              Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                const Text('أهلاً بك',style:TextStyle(color:Colors.white70)),
                Text(profile?['full_name']??api.user?['full_name']??'السائق',maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontSize:21,fontWeight:FontWeight.w900)),
                Text(shift?['restaurant_name']??'حساب السائق',style:const TextStyle(color:Colors.white70,fontSize:13)),
              ])),
              const Icon(Icons.two_wheeler_rounded,color:Color(0xffffd36a),size:42),
            ]),
          ),
          const SizedBox(height:14),
          Row(children:[
            Expanded(child:Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(17)),child:Column(children:[
              Icon(active?Icons.gps_fixed:Icons.gps_not_fixed,color:gpsConnected?Colors.green:Colors.orange,size:25),
              const SizedBox(height:5),Text(gpsConnected?'متصل':'غير متصل',style:const TextStyle(fontWeight:FontWeight.w900)),
              const Text('حالة GPS',style:TextStyle(fontSize:11,color:Colors.black54)),
            ]))),
            const SizedBox(width:9),
            Expanded(child:Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(17)),child:Column(children:[
              const Icon(Icons.schedule_rounded,color:Color(0xffa84b12),size:25),
              const SizedBox(height:5),Text(shift==null?'—':shift!['status'].toString(),style:const TextStyle(fontWeight:FontWeight.w900)),
              const Text('حالة الشفت',style:TextStyle(fontSize:11,color:Colors.black54)),
            ]))),
            const SizedBox(width:9),
            Expanded(child:Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(17)),child:Column(children:[
              const Icon(Icons.notifications_active_outlined,color:Color(0xffa84b12),size:25),
              const SizedBox(height:5),Text('${alerts.where((a)=>a['acknowledged_at']==null).length}',style:const TextStyle(fontWeight:FontWeight.w900)),
              const Text('تنبيهات جديدة',style:TextStyle(fontSize:11,color:Colors.black54)),
            ]))),
          ]),
          const SizedBox(height:20),
          if(shift==null)Container(padding:const EdgeInsets.all(18),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(18)),child:Text(message.isEmpty?'لا يوجد شفت حالي.':message,textAlign:TextAlign.center))
          else ...[
            Container(padding:const EdgeInsets.all(16),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(18),border:Border.all(color:const Color(0xffdce9df))),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              const Text('تفاصيل الشفت',style:TextStyle(fontSize:18,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
              const SizedBox(height:8),
              Text(shift!['restaurant_name']??'المطعم',style:const TextStyle(fontSize:16,fontWeight:FontWeight.bold)),
              const SizedBox(height:4),
              Text('من ${baghdadDisplay(shift!['scheduled_start'])} إلى ${baghdadDisplay(shift!['scheduled_end'])}',style:const TextStyle(color:Colors.black54)),
            ])),
            const SizedBox(height:16),
            FilledButton.tonalIcon(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>DriverNavigationPage(mapboxToken:mapboxAccessToken))),icon:const Icon(Icons.navigation_rounded),label:const Text('فتح الملاحة واختيار الوجهة')),
            const SizedBox(height:8),
            OutlinedButton.icon(
              onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const TrackMapsPrototypePage())),
              icon:const Icon(Icons.explore_rounded),
              label:const Text('تجربة Track Maps الجديدة'),
            ),
            const SizedBox(height:10),
            Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
              const Text('موقعي المباشر',style:TextStyle(fontSize:20,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
              TextButton.icon(onPressed:beginGps,icon:const Icon(Icons.my_location),label:const Text('تحديث GPS')),
            ]),
            if(currentPosition!=null)Container(height:270,clipBehavior:Clip.antiAlias,decoration:BoxDecoration(borderRadius:BorderRadius.circular(20)),child:Stack(children:[
              FlutterMap(
              mapController:mapController,
              options:MapOptions(initialCenter:LatLng(currentPosition!.latitude,currentPosition!.longitude),initialZoom:16,interactionOptions:const InteractionOptions(flags:InteractiveFlag.all)),
              children:[
                TileLayer(urlTemplate:mapTiles,userAgentPackageName:'com.track_biker.driver',maxZoom:19),
                MarkerLayer(markers:[Marker(point:LatLng(currentPosition!.latitude,currentPosition!.longitude),width:70,height:70,child:Container(padding:const EdgeInsets.all(3),decoration:BoxDecoration(color:Colors.white,shape:BoxShape.circle,border:Border.all(color:driverMotion.color,width:3),boxShadow:const [BoxShadow(color:Color(0x33000000),blurRadius:6)]),child:CircleAvatar(radius:28,backgroundColor:Colors.white,backgroundImage:photoOk?NetworkImage(photo):null,child:photoOk?null:Icon(Icons.two_wheeler_rounded,color:driverMotion.color,size:30))))]),
                RichAttributionWidget(attributions:[TextSourceAttribution(mapboxAccessToken.isNotEmpty?'© Mapbox © OpenStreetMap':'© OpenStreetMap',onTap:()=>{})]),
              ],
              ),
              Positioned(right:10,bottom:10,child:FloatingActionButton.small(heroTag:'biker-map-center',onPressed:()=>mapController.move(LatLng(currentPosition!.latitude,currentPosition!.longitude),16),tooltip:'العودة إلى موقعي',child:const Icon(Icons.my_location_rounded))),
            ])) else Container(height:170,decoration:BoxDecoration(color:const Color(0xffe5ece8),borderRadius:BorderRadius.circular(20)),child:const Center(child:Text('بانتظار تحديد موقع GPS...'))),
            const SizedBox(height:10),
            Card(color:gpsConnected?const Color(0xffe8f5ec):const Color(0xfffff3e0),child:ListTile(leading:Icon(gpsConnected?Icons.gps_fixed:Icons.gps_off,color:gpsConnected?Colors.green:Colors.deepOrange),title:Text(gpsConnected?'الاتصال بالخادم يعمل':'تحقق من اتصال GPS والخادم'),subtitle:Text(lastGpsSuccess==null?'لم يصل تحديث موقع ناجح بعد':'آخر إرسال ناجح: ${lastGpsSuccess!.toLocal().toString().substring(11,19)}'))),
            if(currentPosition!=null)Card(
              color:driverMotion.color.withOpacity(.10),
              shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18),side:BorderSide(color:driverMotion.color.withOpacity(.35))),
              child:Padding(padding:const EdgeInsets.symmetric(horizontal:16,vertical:13),child:Row(children:[
                Container(width:46,height:46,decoration:BoxDecoration(color:driverMotion.color.withOpacity(.16),borderRadius:BorderRadius.circular(14)),child:Icon(driverMotion.icon,color:driverMotion.color,size:27)),
                const SizedBox(width:12),
                Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                  Text(driverMotion.label,style:TextStyle(fontWeight:FontWeight.w900,color:driverMotion.color,fontSize:16)),
                  const Text('تقدير الحركة من GPS؛ الازدحام محتمل بعد بطء مستمر',style:TextStyle(fontSize:11,color:Colors.black54)),
                ])),
                Column(crossAxisAlignment:CrossAxisAlignment.end,children:[
                  Text(driverSpeedKmh==null?'—':driverSpeedKmh.toStringAsFixed(0),style:TextStyle(fontSize:25,fontWeight:FontWeight.w900,color:driverMotion.color)),
                  const Text('كم/س',style:TextStyle(fontSize:11,color:Colors.black54)),
                ]),
              ])),
            ),
            if(message.isNotEmpty)Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Text(message,style:const TextStyle(color:Colors.black54))),
            const SizedBox(height:12),
            if(shift!['status']=='awaiting_start')FilledButton(onPressed:start,child:const Text('بدء الشفت والتتبع')),
            if(shift!['status']=='scheduled')const Center(child:Text('ينتظر موعد بداية الشفت')),
            if(shift!['status']=='active')FilledButton(onPressed:busy?null:requestEnd,child:const Text('طلب إنهاء الشفت')),
            if(shift!['status']=='active')OutlinedButton(onPressed:beginGps,child:const Text('إعادة تفعيل GPS')),
            if(shift!['status']=='end_requested')const Center(child:Text('طلبك بانتظار موافقة المدير')),
          ],
          if(alerts.isNotEmpty) ...[
            const SizedBox(height:18),
            const Text('تنبيهات الإدارة',style:TextStyle(fontSize:20,fontWeight:FontWeight.w900,color:Color(0xff173b2f))),
            ...alerts.take(8).map((a)=>Card(color:a['acknowledged_at']==null?const Color(0xfffff3e0):Colors.white,child:ListTile(
              leading:Icon(a['severity']=='urgent'?Icons.warning_rounded:Icons.notifications_active_rounded,color:a['severity']=='urgent'?Colors.red:Colors.deepOrange),
              title:Text(a['title']??'تنبيه'),subtitle:Text(a['message']??''),
              trailing:a['acknowledged_at']==null?TextButton(onPressed:()=>acknowledgeAlert(a['id'].toString()),child:const Text('تم الاطلاع')):const Icon(Icons.check_circle,color:Colors.green),
            ))),
          ],
        ]),
      ),
    );
  }
}

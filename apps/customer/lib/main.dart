import 'package:flutter/material.dart';

void main() => runApp(const CustomerApp());

const red = Color(0xFFE51B23);
const ink = Color(0xFF251616);

class CustomerApp extends StatelessWidget {
  const CustomerApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false, title: 'ZADFOOD',
    theme: ThemeData(useMaterial3: true, colorScheme: ColorScheme.fromSeed(seedColor: red), scaffoldBackgroundColor: const Color(0xFFFFF8F5), fontFamily: 'Roboto'),
    home: const CustomerHome(),
  );
}

class CustomerHome extends StatelessWidget {
  const CustomerHome({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(child: CustomScrollView(slivers: [
      SliverPadding(padding: const EdgeInsets.fromLTRB(20, 18, 20, 28), sliver: SliverList(delegate: SliverChildListDelegate([
        Row(children: [Container(width: 46,height: 46,decoration: BoxDecoration(color:red,borderRadius: BorderRadius.circular(15)),child: const Icon(Icons.room_service,color:Colors.white,size:28)), const SizedBox(width:10), const Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('ZADFOOD',style:TextStyle(fontWeight:FontWeight.w900,fontSize:21,letterSpacing:1)),Text('Order • Enjoy • Repeat',style:TextStyle(color:Colors.black54,fontSize:11))]), const Spacer(), IconButton(onPressed:(){},icon:const Icon(Icons.notifications_none_rounded))]),
        const SizedBox(height:24),
        Container(padding:const EdgeInsets.all(22),decoration:BoxDecoration(gradient:const LinearGradient(colors:[Color(0xFFED252B),Color(0xFFB90917)],begin:Alignment.topLeft,end:Alignment.bottomRight),borderRadius:BorderRadius.circular(28)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('هلا بغداد! 👋',style:TextStyle(color:Colors.white70,fontSize:14)),const SizedBox(height:8),const Text('جوعان؟\nبغداد كلها بيدك.',style:TextStyle(color:Colors.white,fontSize:29,fontWeight:FontWeight.w900,height:1.2)),const SizedBox(height:18),Container(height:48,padding:const EdgeInsets.symmetric(horizontal:14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(15)),child:const Row(children:[Icon(Icons.search,color:red),SizedBox(width:8),Text('ابحث عن مطعم أو وجبتك المفضلة',style:TextStyle(color:Colors.black45,fontSize:12))]))])),
        const SizedBox(height:24), const Text('شنو تشتهي اليوم؟',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900)),const SizedBox(height:12),
        Wrap(spacing:9,runSpacing:9,children:[('🍔','برغر'),('🍕','بيتزا'),('🍗','دجاج'),('🍚','عراقي'),('🍰','حلويات')].map((e)=>Container(padding:const EdgeInsets.symmetric(horizontal:14,vertical:11),decoration:BoxDecoration(color:Colors.white,border:Border.all(color:const Color(0xFFF1DEDA)),borderRadius:BorderRadius.circular(16)),child:Text('${e.$1}  ${e.$2}',style:const TextStyle(fontWeight:FontWeight.w700)))).toList()),
        const SizedBox(height:26),const Row(children:[Text('مطاعم قريبة منك',style:TextStyle(fontSize:19,fontWeight:FontWeight.w900)),Spacer(),Text('عرض الكل',style:TextStyle(color:red,fontWeight:FontWeight.bold))]),const SizedBox(height:12),
        restaurant('🍔','برغر هاوس','برغر • وجبات سريعة','3,500 د.ع','20-30 دقيقة'),restaurant('🍕','بيتزا كورنر','بيتزا • إيطالي','5,000 د.ع','25-40 دقيقة'),restaurant('🍗','كرسبي تايم','دجاج • مقبلات','4,000 د.ع','20-35 دقيقة'),
        const SizedBox(height:16),const Text('ملاحظة: المطاعم والأسعار المعروضة بيانات تجريبية إلى حين إضافة الشركاء الفعليين.',style:TextStyle(color:Colors.black45,fontSize:11)),
      ])))
    ])),
    bottomNavigationBar: NavigationBar(selectedIndex:0, onDestinationSelected:(_){}, destinations:const [NavigationDestination(icon:Icon(Icons.home_outlined),label:'الرئيسية'),NavigationDestination(icon:Icon(Icons.favorite_border),label:'المفضلة'),NavigationDestination(icon:Icon(Icons.receipt_long_outlined),label:'طلباتي'),NavigationDestination(icon:Icon(Icons.person_outline),label:'حسابي')]),
  );
}

Widget restaurant(String emoji,String name,String type,String price,String eta)=>Container(margin:const EdgeInsets.only(bottom:11),padding:const EdgeInsets.all(13),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(20),border:Border.all(color:const Color(0xFFF4E7E3))),child:Row(children:[Container(width:62,height:62,alignment:Alignment.center,decoration:BoxDecoration(color:const Color(0xFFFFE8E4),borderRadius:BorderRadius.circular(16)),child:Text(emoji,style:const TextStyle(fontSize:31))),const SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(name,style:const TextStyle(fontWeight:FontWeight.w900,fontSize:15)),Text(type,style:const TextStyle(color:Colors.black54,fontSize:12)),Text('$price  •  $eta',style:const TextStyle(color:red,fontSize:11,fontWeight:FontWeight.bold))])),const Icon(Icons.chevron_right,color:red)])) ;

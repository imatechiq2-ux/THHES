import 'package:flutter/material.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ZadFoodBikerApp());
}

class ZadFoodBikerApp extends StatelessWidget {
  const ZadFoodBikerApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'ZADFOOD BIKER',
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF14251D)),
          useMaterial3: true,
        ),
        home: const Scaffold(
          body: Center(
            child: Text(
              'ZADFOOD BIKER',
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold),
            ),
          ),
        ),
      );
}

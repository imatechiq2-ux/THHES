import 'package:flutter/material.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ZadFoodRestaurantApp());
}

class ZadFoodRestaurantApp extends StatelessWidget {
  const ZadFoodRestaurantApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'ZADFOOD RESTAURANT',
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF14251D)),
          useMaterial3: true,
        ),
        home: const Scaffold(
          body: Center(
            child: Text(
              'ZADFOOD RESTAURANT',
              style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
            ),
          ),
        ),
      );
}

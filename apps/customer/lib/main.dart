import 'package:flutter/material.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ZadFoodCustomerApp());
}

class ZadFoodCustomerApp extends StatelessWidget {
  const ZadFoodCustomerApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'ZADFOOD',
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF14251D),
            primary: const Color(0xFF14251D),
            secondary: const Color(0xFFC9F36B),
          ),
          useMaterial3: true,
          fontFamily: 'Cairo',
        ),
        home: const Scaffold(
          body: Center(
            child: Text(
              'زاد فود\nZADFOOD',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
            ),
          ),
        ),
      );
}

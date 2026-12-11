import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:socket_io_client/socket_io_client.dart' as io;

/// Shared ZADFOOD backend client. Set API_BASE_URL at build time.
class ZadfoodApi {
  ZadfoodApi._();
  static final ZadfoodApi instance = ZadfoodApi._();
  static const baseUrl = String.fromEnvironment('API_BASE_URL', defaultValue: 'https://zadfood-api-production.up.railway.app');
  String? _token;
  io.Socket? _socket;
  Map<String, String> get _headers => {'Content-Type':'application/json', if (_token != null) 'Authorization':'Bearer $_token'};

  Future<Map<String, dynamic>> _request(String method, String path, {Map<String,dynamic>? body}) async {
    final uri = Uri.parse('$baseUrl$path');
    final response = switch (method) {
      'POST' => await http.post(uri, headers:_headers, body:jsonEncode(body ?? {})),
      'PUT' => await http.put(uri, headers:_headers, body:jsonEncode(body ?? {})),
      _ => await http.get(uri, headers:_headers),
    };
    final decoded = response.body.isEmpty ? <String,dynamic>{} : jsonDecode(response.body) as Map<String,dynamic>;
    if (response.statusCode < 200 || response.statusCode >= 300) throw Exception(decoded['error'] ?? 'Request failed (${response.statusCode})');
    return decoded;
  }

  Future<Map<String,dynamic>> login(String phone,String password) async {
    final result=await _request('POST','/v1/auth/login',body:{'phone':phone,'password':password});
    _token=result['token'] as String?;
    return result;
  }
  Future<Map<String,dynamic>> registerCustomer(String fullName,String phone,String password) async {
    final result=await _request('POST','/v1/auth/register-customer',body:{'fullName':fullName,'phone':phone,'password':password});
    _token=result['token'] as String?;
    return result;
  }
  Future<List<dynamic>> restaurants() async => (await _request('GET','/v1/restaurants'))['restaurants'] as List<dynamic>;
  Future<List<dynamic>> products(String restaurantId) async => (await _request('GET','/v1/restaurants/$restaurantId/products'))['products'] as List<dynamic>;
  Future<List<dynamic>> myOrders() async => (await _request('GET','/v1/customer/orders'))['orders'] as List<dynamic>;
  Future<List<dynamic>> restaurantOrders() async => (await _request('GET','/v1/restaurant/orders'))['orders'] as List<dynamic>;
  Future<List<dynamic>> bikerOffers() async => (await _request('GET','/v1/biker/offers'))['offers'] as List<dynamic>;
  Future<void> claimDelivery(String orderId) async { await _request('POST','/v1/orders/$orderId/claim'); }

  void connectLive({String? orderId}) {
    _socket?.dispose();
    _socket=io.io(baseUrl,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':_token,if(orderId!=null)'orderId':orderId}).disableAutoConnect().build());
    _socket!.connect();
  }
  void onOrderUpdate(void Function(dynamic) callback)=>_socket?.on('order:status',callback);
  void onNewOrder(void Function(dynamic) callback)=>_socket?.on('order:new',callback);
  void dispose(){_socket?.dispose();_socket=null;}
}

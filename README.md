# ZadFood Manager & Biker — زاد فود

تطبيق Android موحّد لإدارة سائقي المطاعم وتتبعهم، مع واجهات مختلفة حسب دور الحساب.

## مكونات التطبيق
- **مشرف المنصة:** ينشئ حساب صاحب المطعم ويربطه بمطعمه.
- **صاحب المطعم:** ينشئ حسابات سائقيه، يحدد شفتاتهم، ويراقب مواقعهم وسرعتهم وحالة حركتهم على خريطة.
- **السائق:** يرى شفته، يبدأ العمل عند حلول موعده، يشارك موقع GPS، ويطلب إنهاء الشفت بانتظار موافقة المدير.

## إدارة الشفتات
- تخزين التوقيتات كـ `timestamptz` وعرضها باستخدام `Asia/Baghdad`.
- دعم الشفتات التي تتجاوز منتصف الليل.
- إشعار بداية الموعد وتفعيل التتبع بعد بدء السائق للشفت.
- طلب إنهاء مبكر يحتاج موافقة أو رفض المدير.
- إنهاء الشفت تلقائياً عند حلول موعد نهايته المجدول.

## المستودع
- التطبيق الموحد: `apps/manager_biker`
- الخادم: `backend` — Node.js 24 + TypeScript + Express + Socket.IO
- قاعدة البيانات: PostgreSQL على Railway.
- Firebase project: `zadfood-f3334`
- Android applicationId: `com.zadfood.biker` (يعاد استخدام تسجيل Firebase الحالي للسائق).

## API
الإنتاج الحالي للخادم: https://zadfood-api-production.up.railway.app

أهم المسارات الجديدة:
- `GET /v1/admin/restaurants`
- `POST /v1/admin/restaurants/:restaurantId/manager`
- `POST /v1/restaurant/bikers` و `GET /v1/restaurant/bikers`
- `POST /v1/restaurant/shifts` و `GET /v1/restaurant/shifts`
- `GET /v1/biker/shift` و `POST /v1/biker/shifts/:id/start`
- `POST /v1/biker/shifts/:id/end-request`
- `GET /v1/restaurant/shift-end-requests`
- `POST /v1/restaurant/shift-end-requests/:id/decision`
- `POST /v1/biker/location` و `GET /v1/restaurant/live-locations`

مخطط PostgreSQL قابل لإعادة التطبيق عند تشغيل الخادم، والتغييرات الجديدة إضافية ولا تحذف بيانات الطلبات الحالية.

## بناء APK
GitHub Actions workflow:
`.github/workflows/manager-biker-apk.yml`

يشغّل فحص TypeScript وFlutter analysis ثم يبني APK تجريبياً. Android project يتم توليده داخل CI، ويُرفع الناتج كـ artifact باسم `ZadFood-Manager-Biker-APK`. نسخة الاختبار ليست موقعة بمفتاح إصدار Google Play.

## متطلبات قبل الإطلاق الكامل
1. إضافة Firebase Admin service-account JSON إلى متغير Railway باسم `FIREBASE_SERVICE_ACCOUNT_JSON` حتى تعمل إشعارات FCM عندما يكون التطبيق مغلقاً.
2. تفعيل مزود بيانات المرور والازدحام وإغلاق الطرق وإضافة مفتاح API صالح؛ الخريطة الحالية تعرض خريطة أساس فقط ولا تستنتج إغلاق الطرق من GPS.
3. اختبار التتبع في الخلفية على أجهزة Android فعلية، مع منح السائق إذن الموقع «السماح طوال الوقت» وإشعارات الخدمة.
4. إعداد مفتاح توقيع Android خاص بالإنتاج قبل نشر APK على Google Play.
5. التأكد من وجود حساب مشرف منصة `admin` في قاعدة البيانات لإنشاء حسابات أصحاب المطاعم.

## الخصوصية وحدود GPS
- لا يبدأ التتبع إلا أثناء شفت نشط وبعد موافقة السائق على أذونات الموقع.
- السرعة تقديرية من GPS وليست عداداً معتمداً.
- حالة التوقف استنتاج مبسط من السرعة والإحداثيات.
- لا يمكن لـ GPS وحده تأكيد ازدحام أو طريق مغلق أو حادث.

# يد بيد SMS Sender (Flutter Android Gateway)

تطبيق أندرويد مخصص لإرسال رسائل SMS الخاصة بمنصة **يد بيد** مباشرة عبر شريحة الهاتف (SIM 1 / SIM 2) بدون الحاجة لاشتراك بوابة رسائل مدفوعة.

## المزايا
- يسحب الرسائل المعلقة من الباك إند (`GET /api/sms-gateway/pending`) بشكل آمن عبر `X-SMS-GATEWAY-KEY`.
- يدعم شريحتي **SIM 1** و **SIM 2** عبر `SubscriptionManager` و `SmsManager` الأصلي في أندرويد (بدون إضافات خارجية معطوبة).
- **تحكم مركزي من الباك إند ولوحة الأدمن**:
  - إذا فعّل الأدمن **«قفل اختيار الشريحة على الهاتف» (`lock_sim_selection = true`)**، يتم تعطيل اختيار الشريحة داخل التطبيق فوراً وتُفرض الشريحة المحددة من السيرفر.
  - إذا كان القفل مفتوحاً (`false`)، يستطيع صاحب الهاتف اختيار SIM 1 أو SIM 2 بحرية.
- يعمل في الخلفية عبر **Android Foreground Service** مع إشعار دائم وزر استثناء البطارية.

## خطوات بناء الـ APK (للمستودع المستقل)
1. ارفع هذا المجلد إلى مستودع GitHub جديد (مثلاً `alnajashia/ydan-biad-sms-sender`).
2. على جهازك (مع Flutter SDK 3.22+):
   ```bash
   flutter create . --platforms=android --org com.ydanbiad --project-name ydan_biad_sms_sender
   ```
   *(ملاحظة: تأكد بعد `flutter create` من بقاء ملفات `AndroidManifest.xml` و `MainActivity.kt` و `SmsGatewayService.kt` و `lib/` كما هي من هذا الأرشيف — أو نفّذ `flutter create` في مجلد فارغ ثم انسخ `pubspec.yaml` و `lib/` و `android/app/src/main/` فوقه).*
3. شغّل:
   ```bash
   flutter pub get
   flutter build apk --release --dart-define=SMS_GATEWAY_KEY=YOUR_NEW_SECRET_KEY
   ```
   *(المفتاح يُحقن وقت البناء فقط ولا يُحفظ في Git؛ الموظف لا يُدخل أي رابط أو مفتاح داخل التطبيق. بناء بدون `--dart-define` ينتج تطبيقاً بمفتاح فارغ لن يتصل.)*
4. ثبّت ملف `build/app/outputs/flutter-apk/app-release.apk` على جهاز الأندرويد.
5. في **CranL → Environment Variables** أضف مفتاحاً سرياً عشوائياً:
   ```env
   SMS_GATEWAY_KEY=ضع_مفتاحاً_سرياً_طويلاً_هنا
   ```
6. افتح التطبيق (مربوط مسبقاً بالنظام، دون إدخال رابط أو مفتاح)، امنح الصلاحيات، واضغط **تشغيل بوابة الإرسال**.

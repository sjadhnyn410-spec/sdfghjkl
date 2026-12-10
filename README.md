# idk plus

متجر iOS خاص + لوحة تحكم، مبني على فورك من [Feather](https://github.com/claration/feather)
مع توقيع IPA **على الجهاز نفسه** و بوابة تفعيل على الحافة (Cloudflare Workers).

> **مهم:** هذا المشروع مشتق من Feather المرخّص **GPL-3.0**. أي توزيع يلزمك
> بنشر هذه الشيفرة كاملة. اقرأ [`LICENSE-COMPLIANCE.md`](LICENSE-COMPLIANCE.md)
> قبل أن تعطي التطبيق لأي شخص.

---

## ما يحتويه المستودع

```
.
├── Feather/                    تطبيق iOS (SwiftUI) — المتجر + لوحة التحكم
├── Zsign/                      محرك التوقيع (vendored — كان submodule)
├── IDeviceKitten/              مكتبة الاتصال بالجهاز (vendored)
├── AltSourceKit/  NimbleKit/   حزم داخلية من Feather
├── backend/
│   ├── worker/                 Cloudflare Worker + wrangler.toml + اختبارات
│   ├── supabase/               schema.sql (جداول، RLS، RPC، buckets)
│   └── scripts/                build-local.sh  deploy-edge.sh
├── web/activation/             بوابة التفعيل (index.html)
├── web-admin/                  لوحة تحكم الويب + اختبار Playwright
├── artwork/                    الأيقونات (base/dark/tint)
├── patches/                    خريطة تعديلات الفورك + نسخ .orig
├── docs/                       المعمارية، النشر، الأمان، التزويد
└── .github/workflows/          بناء IPA + نشر الـ Worker
```

## البدء السريع

```bash
git clone <repo-url> && cd idk-plus

# 1) قاعدة البيانات
psql "$SUPABASE_DB_URL" -f backend/supabase/schema.sql

# 2) الـ API على Cloudflare
cp backend/scripts/.env.example backend/scripts/.env
chmod 600 backend/scripts/.env && $EDITOR backend/scripts/.env
./backend/scripts/deploy-edge.sh

# 3) التطبيق (macOS)
make                    # -> packages/Feather.ipa (غير موقّع)
open Feather.xcworkspace   # أو افتحه في Xcode
```

## كيف يعمل التثبيت

```
المستخدم يضغط «توقيع وتثبيت»
  ← فحص التفعيل على الخادم (لكل طلب، لا كاش)
  ← Workers يعيد رابطاً موقّعاً صالحاً 5 دقائق
  ← التنزيل إلى مساحة التطبيق
  ← zsign يوقّع محلياً بشهادة الجهاز
  ← خادم محلي مؤقت يقدّم الحزمة + manifest.plist
  ← itms-services://
```

## الهوية

| العنصر | القيمة | مكان التغيير |
|---|---|---|
| الاسم | **idk plus** | `PlusStoreConfig.storeName` + `CFBundleDisplayName` |
| bundle id | `com.plusstore.app` | `Feather.xcconfig` |
| scheme | `idkplus://` | `Info.plist` |
| الأيقونة | `artwork/icon-*.png` | `AppIcon.appiconset/` |

## الاختبارات

```bash
cd backend/worker && node --test test/       # 19 اختبار عقد
cd web-admin && node test-panel.mjs          # 10 اختبار واجهة (Playwright)
```

## ما لا يفعله هذا المشروع (بشكل مقصود)

- **لا يعترض DNS الجهاز.** الفتح يعتمد على توكن لكل جهاز يُتحقق منه على الحافة.
- **لا يحجب `ocsp.apple.com`.** حجب التحقق من الإلغاء يُبقي الشهادات الملغاة
  صالحة، وهذا تجاوز أمني.
- **لا يشارك ملف `.p12` بين المشتركين.** لكل جهاز مادة توقيع خاصة به، مشفّرة
  بـ AES-256-GCM.

## الترخيص

الشيفرة الموروثة من Feather: **GPL-3.0** (انظر `LICENSE`).
الـ backend (Worker, SQL, web) ملكك — GPL لا يفرض شبكة على الخدمات المنفصلة.

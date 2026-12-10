# البناء والنشر بدون GitHub

كل شيء في هذا المشروع قابل للتشغيل من جهازك. الـ workflows في
`scripts/github-workflows-optional/` مجرد سكرتارية تُغلّف نفس الأوامر — لا شيء
فيها ضروري.

---

## لماذا لا يوجد ملف IPA جاهز هنا

بناء تطبيق iOS يحتاج **أدوات Apple نفسها**: `xcodebuild` + iOS SDK + توقيع.
هذه تعمل على macOS فقط. لا يوجد بديل يعمل على Linux أو Windows، ولا يوجد
طريقة لتوليد IPA صالح بدونها.

لذلك الحل الصحيح ليس "IPA من سيرفر"، بل **سكربت يبنيIPA على ماك بأمر واحد**.

## البناء على ماك

### المتطلبات (مرة واحدة)

```bash
# 1. Xcode من App Store (وليس Command Line Tools فقط)
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept

# 2. Homebrew ثم xcodegen (السكربت يثبّته تلقائياً إن وُجد brew)
brew install xcodegen
```

### البناء

```bash
./scripts/build-local.sh
```

الناتج: `build/PlusStore.ipa` + ملف SHA-256.

السكربت يفعل بالتسلسل:

1. يفحص الإصدارات ويفشل مبكراً برسالة عربية واضحة بدل خطأ `xcodebuild` غامض
2. ينزّل محرك zsign عند commit محدد
3. يولّد `PlusStore.xcodeproj` من `project.yml`
4. يحل حزم Swift (OpenSSL.xcframework — يحتاج إنترنت مرة واحدة)
5. يبني Archive بـ `CODE_SIGNING_ALLOWED=NO`
6. يجمّع `Payload/` ويضغطه إلى IPA
7. **يتحقق أن رموز `ZBundle` موجودة في الملف التنفيذي** — بناء ينجح لكن يفقد
   محرك التوقيع أسوأ من بناء يفشل

### الحزمة الموقّعة (بديل مباشر)

إن أردت تثبيتاً فورياً على جهاز دون تشغيل المنظومة كاملة:

```bash
P12_PATH=~/certs/dist.p12 \
P12_PASS='your-password' \
PROVISION_PATH=~/certs/dist.mobileprovision \
  ./scripts/build-local.sh --sign
```

الناتج `build/signed/PlusStore-signed.ipa` — ثبّته بـ **Apple Configurator**
أو Finder. السكربت يتحقق أيضاً أن ملف التزويد يحتوي على UDIDs فعلاً، وينبّهك
إن كان Development بدل Ad Hoc.

> **مهم:** الحزمة غير الموقّعة هي الحمولة التي يستهلكها التطبيق نفسه (يوقّعها
> على الجهاز). الحزمة الموقّعة هنا للاختبار السريع أو كبديل إذا رفض iOS
> التثبيت عبر `itms-services` من الخادم المحلي — راجع
> `docs/ARCHITECTURE.md §7`.

## نشر الـ Worker بدون GitHub

```bash
cp scripts/.env.example scripts/.env
chmod 600 scripts/.env
$EDITOR scripts/.env        # املأ الأسرار
./scripts/deploy-edge.sh
```

خيارات:

| الأمر | النتيجة |
|---|---|
| `./scripts/deploy-edge.sh` | فحص + نشر + دفع الأسرار + فحص صحة |
| `./scripts/deploy-edge.sh --dry-run` | فحص وبناء بدون نشر |
| `./scripts/deploy-edge.sh --local` | تشغيل محلي على `127.0.0.1:8787` |

السكربت يرفض النشر إذا:

- أي سر ناقص
- `ENCRYPTION_KEY` لا يفكّ إلى 32 بايت بالضبط
- اختبارات العقد (19 اختباراً) فشلت
- صلاحيات `.env` مكشوفة (ينبّه فقط)

### توليد الأسرار

```bash
openssl rand -base64 32   # ENCRYPTION_KEY   (32 بايت بالضبط)
openssl rand -base64 48   # MANIFEST_HMAC_KEY
openssl rand -hex 32      # ADMIN_API_KEY
openssl rand -hex 16      # INVITE_CODE
```

> تحذير: تغيير `ENCRYPTION_KEY` يُبطل كل الشهادات المخزّنة — ستحتاج إعادة رفع
> ملفات `.p12` لكل مشترك.

## إن أردت CI لاحقاً

الملفان موجودان في `scripts/github-workflows-optional/`. لنقلهما:

```bash
mkdir -p .github/workflows
cp scripts/github-workflows-optional/*.yml .github/workflows/
```

ثم أضف الأسرار نفسها في GitHub Secrets. لا يوجد اختلاف وظيفي — نفس الأوامر.

## استكشاف الأخطاء

| العرض | السبب | الحل |
|---|---|---|
| `xcodebuild غير موجود` | Xcode غير مثبّت أو غير مفعّل | `sudo xcode-select -s /Applications/Xcode.app` |
| `أدوات سطر الأوامر مفعّلة بدل Xcode` | Command Line Tools هي النشطة | أمر `xcode-select` أعلاه |
| فشل حل حزم Swift | لا إنترنت أو GitHub محجوب | تحقق من الشبكة؛ الحزم تُجلب مرة واحدة فقط |
| `المحرك غير مرتبط` | `vendor/zsign` ناقص | `./ios/scripts/bootstrap-zsign.sh` |
| `فشل التوقيع` | الجهاز غير مضاف للتزويد أو كلمة مرور خاطئة | راجع `docs/PROVISIONING.md` |
| التثبيت يفشل على الجهاز | profile من نوع Development | استخدم Ad Hoc + أضف UDID |

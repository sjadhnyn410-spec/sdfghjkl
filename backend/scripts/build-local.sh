#!/usr/bin/env bash
# =============================================================================
#  build-local.sh — بناء PlusStore كاملاً على جهاز Mac، بدون GitHub Actions
#
#  لماذا هذا السكربت:
#    الـ workflows في .github/ مجرد سكرتارية تُغلّف هذه الأوامر نفسها. كل خطوة
#    في build.yml يمكن تشغيلها محلياً. هذا السكربت يفعل ذلك بالضبط، لذا لا تحتاج
#    GitHub ولا أي سيرفر خارجي ولا رفع الكود لأي مكان.
#
#  المتطلبات (مرة واحدة):
#    - macOS 14+ مع Xcode 16.2 من App Store
#    - xcode-select --install
#    - brew install xcodegen        (السكربت يحاول تثبيته تلقائياً إن لم يوجد)
#
#  الاستخدام:
#    ./scripts/build-local.sh                  # IPA غير موقّع
#    ./scripts/build-local.sh --open           # يفتح المشروع في Xcode بدل البناء
#    P12_PATH=... P12_PASS=... PROVISION_PATH=... \
#      ./scripts/build-local.sh --sign         # IPA موقّع وجاهز للتثبيت
#
#  الناتج:
#    build/PlusStore.ipa            (+ .sha256)
#    build/signed/PlusStore-signed.ipa   (مع --sign)
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS_DIR="${ROOT}/ios"
BUILD_DIR="${ROOT}/build"
DERIVED="${BUILD_DIR}/DerivedData"
ARCHIVE="${BUILD_DIR}/PlusStore.xcarchive"
CONFIG="${CONFIG:-Release}"
SCHEME="PlusStore"
XCODE_VERSION_EXPECTED="${XCODE_VERSION_EXPECTED:-16.2}"

DO_SIGN=0
DO_OPEN=0
for arg in "$@"; do
  case "${arg}" in
    --sign)   DO_SIGN=1 ;;
    --open)   DO_OPEN=1 ;;
    --debug)  CONFIG="Debug" ;;
    -h|--help) sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "خيار غير معروف: ${arg}" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# مساعدات الإخراج
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_OK=$'\033[0;32m'; C_ERR=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_OK=""; C_ERR=""; C_WARN=""; C_DIM=""; C_OFF=""
fi

step()  { printf '\n%s==> %s%s\n' "$C_DIM" "$*" "$C_OFF"; }
ok()    { printf '%s  ✓ %s%s\n' "$C_OK" "$*" "$C_OFF"; }
warn()  { printf '%s  ! %s%s\n' "$C_WARN" "$*" "$C_OFF"; }
die()   { printf '%s  ✗ %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 0. فحص البيئة — نفشل مبكراً برسالة مفهومة بدل خطأ xcodebuild غامض
# ---------------------------------------------------------------------------
step "فحص البيئة"

[[ "$(uname -s)" == "Darwin" ]] \
  || die "هذا السكربت يعمل على macOS فقط. بناء iOS يحتاج أدوات Apple — لا يوجد بديل على Linux/Windows."

command -v xcodebuild >/dev/null 2>&1 || die "xcodebuild غير موجود. ثبّت Xcode من App Store ثم: sudo xcode-select -s /Applications/Xcode.app"
command -v xcrun      >/dev/null 2>&1 || die "xcrun غير موجود. راجع تثبيت Xcode."

ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
case "${ACTIVE_DEV_DIR}" in
  */CommandLineTools) die "أدوات سطر الأوامر مفعّلة بدل Xcode. نفّذ: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" ;;
esac

XCODE_VER="$(xcodebuild -version | awk '/Xcode/ {print $2}')"
SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || echo "?")"
ok "Xcode ${XCODE_VER} — iOS SDK ${SDK_VER}"
if [[ "${XCODE_VER}" != "${XCODE_VERSION_EXPECTED}"* ]]; then
  warn "المتوقع Xcode ${XCODE_VERSION_EXPECTED}، الموجود ${XCODE_VER}. عادةً يعمل، لكن إن ظهر خطأ غريب فسببه اختلاف الإصدار."
fi

# الترخيص غير المقبول يعطي فشلاً محيراً لاحقاً
if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
  warn "يبدو أن Xcode لم يُكمل إعداده الأول."
  echo "      نفّذ: sudo xcodebuild -license accept && xcodebuild -runFirstLaunch"
fi

# ---------------------------------------------------------------------------
# 1. أدوات مساعدة: xcodegen
# ---------------------------------------------------------------------------
step "التحقق من xcodegen"

if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    warn "xcodegen غير موجود — جارٍ تثبيته عبر Homebrew…"
    brew install xcodegen
  else
    die "xcodegen مطلوب وHomebrew غير مثبّت. ثبّت Homebrew (https://brew.sh) ثم: brew install xcodegen"
  fi
fi
ok "xcodegen $(xcodegen --version | awk '{print $2}')"

# ---------------------------------------------------------------------------
# 2. تنزيل محرك zsign (مثبّت على commit محدد — بناء قابل للتكرار)
# ---------------------------------------------------------------------------
step "تهيئة محرك التوقيع zsign"
"${ROOT}/ios/scripts/bootstrap-zsign.sh"
ok "zsign عند $(cat "${IOS_DIR}/vendor/zsign/VENDORED_COMMIT")"

# ---------------------------------------------------------------------------
# 3. توليد مشروع Xcode من project.yml
# ---------------------------------------------------------------------------
step "توليد PlusStore.xcodeproj"
cd "${IOS_DIR}"
xcodegen generate
ok "تم التوليد"

if (( DO_OPEN )); then
  open PlusStore.xcodeproj
  echo "فُتح المشروع في Xcode. للبناء من الواجهة: ⌘B"
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. حل حزم Swift — يحتاج إنترنت مرة واحدة فقط (OpenSSL.xcframework)
# ---------------------------------------------------------------------------
step "حل حزم Swift"
xcodebuild -resolvePackageDependencies \
  -project PlusStore.xcodeproj \
  -scheme "${SCHEME}" >/dev/null
ok "OpenSSL.xcframework جاهز"

# ---------------------------------------------------------------------------
# 5. Archive غير موقّع
#    CODE_SIGNING_ALLOWED=NO هو ما يسمح بالبناء بدون أي شهادة.
# ---------------------------------------------------------------------------
step "بناء Archive (${CONFIG}) — قد يستغرق عدة دقائق"

rm -rf "${ARCHIVE}" "${DERIVED}"
mkdir -p "${BUILD_DIR}"

xcodebuild archive \
  -project PlusStore.xcodeproj \
  -scheme "${SCHEME}" \
  -configuration "${CONFIG}" \
  -destination "generic/platform=iOS" \
  -sdk iphoneos \
  -archivePath "${ARCHIVE}" \
  -derivedDataPath "${DERIVED}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  EXPANDED_CODE_SIGN_IDENTITY="" \
  ENABLE_BITCODE=NO \
  -quiet || die "فشل البناء. للمخرجات الكاملة أعد التشغيل بدون -quiet، أو افتح المشروع: ./scripts/build-local.sh --open"

[[ -d "${ARCHIVE}" ]] || die "لم يُنتج البناء أي .xcarchive"

APP_PATH="${ARCHIVE}/Products/Applications/PlusStore.app"
[[ -d "${APP_PATH}" ]] || die "لم يُعثر على PlusStore.app داخل الأرشيف"
ok "تم إنشاء الأرشيف"

# ---------------------------------------------------------------------------
# 6. تجميع Payload -> IPA
# ---------------------------------------------------------------------------
step "تجميع الحزمة"

STAGE="${BUILD_DIR}/stage"
rm -rf "${STAGE}"
mkdir -p "${STAGE}/Payload"
cp -R "${APP_PATH}" "${STAGE}/Payload/"

# إزالة أي توقيع متبقٍ حتى يكون الناتج غير موقّع بشكل قاطع
rm -rf "${STAGE}/Payload/PlusStore.app/_CodeSignature"
rm -f  "${STAGE}/Payload/PlusStore.app/embedded.mobileprovision"

UNSIGNED_IPA="${BUILD_DIR}/PlusStore.ipa"
rm -f "${UNSIGNED_IPA}"
( cd "${STAGE}" && zip -qry "${UNSIGNED_IPA}" Payload )
rm -rf "${STAGE}"

[[ -s "${UNSIGNED_IPA}" ]] || die "الحزمة الناتجة فارغة"
shasum -a 256 "${UNSIGNED_IPA}" | tee "${UNSIGNED_IPA}.sha256" >/dev/null
ok "$(du -h "${UNSIGNED_IPA}" | cut -f1)  ->  ${UNSIGNED_IPA}"

# ---------------------------------------------------------------------------
# 7. تحقق: هل محرك zsign مرتبط فعلاً داخل الملف التنفيذي؟
#    بناء ينجح لكن يفقد المحرك أسوأ من بناء يفشل.
# ---------------------------------------------------------------------------
step "التحقق من ربط محرك التوقيع"
TMP_BIN="${BUILD_DIR}/.bin"
unzip -p "${UNSIGNED_IPA}" Payload/PlusStore.app/PlusStore > "${TMP_BIN}" 2>/dev/null \
  || die "لا يوجد ملف تنفيذي داخل الحزمة"

if nm -gU "${TMP_BIN}" 2>/dev/null | grep -q "ZBundle"; then
  ok "رموز zsign موجودة (ZBundle)"
else
  rm -f "${TMP_BIN}"
  die "المحرك غير مرتبط. تأكد أن vendor/zsign موجود وأن target يشير إليه."
fi
rm -f "${TMP_BIN}"

# ---------------------------------------------------------------------------
# 8. اختياري: توقيع مسبق بشهادة حقيقية (بديل إذا رفض iOS تثبيت itms-services)
# ---------------------------------------------------------------------------
if (( DO_SIGN )); then
  step "توقيع الحزمة بالشهادة"

  : "${P12_PATH:?مع --sign يجب تعيين P12_PATH}"
  : "${P12_PASS:?مع --sign يجب تعيين P12_PASS}"
  : "${PROVISION_PATH:?مع --sign يجب تعيين PROVISION_PATH}"

  [[ -f "${P12_PATH}" ]]       || die "P12_PATH غير موجود: ${P12_PATH}"
  [[ -f "${PROVISION_PATH}" ]] || die "PROVISION_PATH غير موجود: ${PROVISION_PATH}"

  # zsign نبني منه نسخة CLI على الماك — نفس المحرك الموجود داخل التطبيق
  ZSIGN_BIN="${BUILD_DIR}/zsign-cli"
  if [[ ! -x "${ZSIGN_BIN}" ]]; then
    warn "بناء zsign CLI مرة واحدة (يحتاج openssl من Homebrew)…"
    command -v brew >/dev/null 2>&1 || die "Homebrew مطلوب لبناء zsign CLI"
    brew list openssl@3 >/dev/null 2>&1 || brew install openssl@3
    ( cd "${IOS_DIR}/vendor/zsign/build/macos" && make clean && make )
    cp "${IOS_DIR}/vendor/zsign/bin/zsign" "${ZSIGN_BIN}"
  fi
  ok "zsign CLI جاهز"

  SIGNED_DIR="${BUILD_DIR}/signed"
  mkdir -p "${SIGNED_DIR}"
  SIGNED_IPA="${SIGNED_DIR}/PlusStore-signed.ipa"

  "${ZSIGN_BIN}" \
    -k "${P12_PATH}" \
    -p "${P12_PASS}" \
    -m "${PROVISION_PATH}" \
    -o "${SIGNED_IPA}" \
    "${UNSIGNED_IPA}" || die "فشل التوقيع — تأكد أن الجهاز مضاف إلى ملف التزويد وأن كلمة المرور صحيحة"

  [[ -s "${SIGNED_IPA}" ]] || die "الحزمة الموقّعة فارغة"
  shasum -a 256 "${SIGNED_IPA}" > "${SIGNED_IPA}.sha256"
  ok "موقّعة -> ${SIGNED_IPA}"

  # تذكير بقيد مهم
  PROV_UDIDS=$(grep -oE '<string>[0-9A-Fa-f]{16,64}</string>' "${PROVISION_PATH}" 2>/dev/null | wc -l | tr -d ' ')
  if [[ "${PROV_UDIDS}" == "0" ]]; then
    warn "ملف التزويد لا يحتوي على UDIDs. قد يكون Development وليس Ad Hoc — التثبيت سيفشل على جهاز حقيقي."
  else
    ok "ملف التزويد يحتوي ${PROV_UDIDS} معرّف جهاز"
  fi
fi

# ---------------------------------------------------------------------------
# 9. الخلاصة
# ---------------------------------------------------------------------------
cat <<EOF

${C_OK}تم البناء بنجاح${C_OFF}

  غير موقّعة : ${UNSIGNED_IPA}
  SHA-256    : $(cut -d' ' -f1 "${UNSIGNED_IPA}.sha256")
$( (( DO_SIGN )) && echo "  موقّعة     : ${BUILD_DIR}/signed/PlusStore-signed.ipa" )

الخطوات التالية:

  1) الحزمة غير الموقّعة هي الحمولة التي يستهلكها التطبيق نفسه. ارفعها إلى
     bucket «payloads» في Supabase:
       ${C_DIM}supabase storage cp "${UNSIGNED_IPA}" ss:///payloads/plusstore/PlusStore-1.0.0.ipa${C_OFF}
     ثم أضف صفاً في جدول builds بـ object_path و sha256.

  2) للنشر على جهاز حقيقي بسرعة بدون كل المنظومة، استخدم الملف الموقّع
     مع Apple Configurator أو Finder.

  3) إذا رفض iOS تثبيت itms-services من الخادم المحلي (راجع
     docs/ARCHITECTURE.md §7) فالحزمة الموقّعة هي البديل الجاهز.

EOF

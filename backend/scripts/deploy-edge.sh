#!/usr/bin/env bash
# =============================================================================
#  deploy-edge.sh — نشر Cloudflare Worker محلياً، بدون GitHub Actions
#
#  يقرأ الأسرار من ملف .env محلي (خارج git) بدل GitHub Secrets، وينشر مباشرة
#  إلى Cloudflare من جهازك.
#
#  الإعداد (مرة واحدة):
#    cp scripts/.env.example scripts/.env
#    chmod 600 scripts/.env
#    # ثم املأ القيم داخل scripts/.env
#    npx wrangler login          # أو ضع CLOUDFLARE_API_TOKEN في .env
#
#  الاستخدام:
#    ./scripts/deploy-edge.sh                # فحص ثم نشر
#    ./scripts/deploy-edge.sh --dry-run      # فحص فقط بدون نشر
#    ./scripts/deploy-edge.sh --local        # تشغيل محلي على 8787 للاختبار
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKER_DIR="${ROOT}/worker"
ENV_FILE="${ROOT}/scripts/.env"
WRANGLER="npx --yes wrangler@4.42.0"

MODE="deploy"
for arg in "$@"; do
  case "${arg}" in
    --dry-run) MODE="dry-run" ;;
    --local)   MODE="local" ;;
    -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "خيار غير معروف: ${arg}" >&2; exit 2 ;;
  esac
done

if [[ -t 1 ]]; then
  C_OK=$'\033[0;32m'; C_ERR=$'\033[0;31m'; C_WARN=$'\033[0;33m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_OK=""; C_ERR=""; C_WARN=""; C_DIM=""; C_OFF=""
fi
step() { printf '\n%s==> %s%s\n' "$C_DIM" "$*" "$C_OFF"; }
ok()   { printf '%s  ✓ %s%s\n' "$C_OK" "$*" "$C_OFF"; }
warn() { printf '%s  ! %s%s\n' "$C_WARN" "$*" "$C_OFF"; }
die()  { printf '%s  ✗ %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. تحميل .env
# ---------------------------------------------------------------------------
step "تحميل الإعدادات"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${ENV_FILE}"
  set +a
  ok "قُرئ ${ENV_FILE}"
  # فحص الصلاحيات يجب أن يعمل على BSD (macOS) وGNU (Linux). `stat -f` تعني
  # شيئاً مختلفاً تماماً في GNU (حالة نظام الملفات)، لذا نجرّب الصيغة ونفحص
  # أن الناتج رقمي فعلاً بدل الاعتماد على رمز الخروج.
  PERMS=""
  if candidate=$(stat -f '%Lp' "${ENV_FILE}" 2>/dev/null) && [[ "${candidate}" =~ ^[0-7]{3,4}$ ]]; then
    PERMS="${candidate}"
  elif candidate=$(stat -c '%a' "${ENV_FILE}" 2>/dev/null) && [[ "${candidate}" =~ ^[0-7]{3,4}$ ]]; then
    PERMS="${candidate}"
  fi

  if [[ -n "${PERMS}" && "${PERMS}" != "600" ]]; then
    warn "صلاحيات .env هي ${PERMS} — يُفضّل: chmod 600 ${ENV_FILE}"
  elif [[ -n "${PERMS}" ]]; then
    ok "صلاحيات .env آمنة (${PERMS})"
  fi
else
  warn "لا يوجد ${ENV_FILE} — سأعتمد على متغيرات البيئة الحالية"
fi

# ---------------------------------------------------------------------------
# 2. فحص الأسرار المطلوبة قبل أي نشر
# ---------------------------------------------------------------------------
step "فحص الأسرار"

REQUIRED=(SUPABASE_URL SUPABASE_SERVICE_ROLE_KEY ENCRYPTION_KEY MANIFEST_HMAC_KEY ADMIN_API_KEY)
MISSING=()
for name in "${REQUIRED[@]}"; do
  if [[ -z "${!name:-}" ]]; then MISSING+=("${name}"); fi
done

if (( ${#MISSING[@]} > 0 )); then
  echo
  for m in "${MISSING[@]}"; do printf '      %sناقص: %s%s\n' "$C_ERR" "$m" "$C_OFF"; done
  echo
  echo "  أنشئ القيم المفقودة:"
  echo "    ENCRYPTION_KEY   ->  openssl rand -base64 32    (يجب أن يفكّ إلى 32 بايت)"
  echo "    MANIFEST_HMAC_KEY->  openssl rand -base64 48"
  echo "    ADMIN_API_KEY    ->  openssl rand -hex 32"
  die "أكمل ${ENV_FILE} ثم أعد المحاولة"
fi

# ENCRYPTION_KEY يجب أن يكون 32 بايت بالضبط بعد فك base64
KEY_BYTES=$(printf '%s' "${ENCRYPTION_KEY}" | base64 --decode 2>/dev/null | wc -c | tr -d ' ')
[[ "${KEY_BYTES}" == "32" ]] \
  || die "ENCRYPTION_KEY يفكّ إلى ${KEY_BYTES} بايت، والمطلوب 32 بالضبط. أنشئه بـ: openssl rand -base64 32"
ok "الأسرار مكتملة و ENCRYPTION_KEY بطول صحيح"

# ---------------------------------------------------------------------------
# 3. فحص التكوين والاختبارات
# ---------------------------------------------------------------------------
step "فحص الكود"
cd "${WORKER_DIR}"

node --check worker.js
ok "صياغة worker.js سليمة"

node --test test/ 2>&1 | tail -5
ok "اختبارات العقد نجحت"

if [[ "${MODE}" == "local" ]]; then
  step "تشغيل محلي"
  echo "  العنوان: http://127.0.0.1:8787"
  echo "  للتجربة: curl -s http://127.0.0.1:8787/healthz"
  echo "  للإيقاف: Ctrl+C"
  echo
  # في الوضع المحلي لا نرسل الأسرار إلى Cloudflare، بل نمرّرها كـ vars للـ dev
  ${WRANGLER} dev --local --port 8787 \
    --var "SUPABASE_URL:${SUPABASE_URL}" \
    --var "SUPABASE_SERVICE_ROLE_KEY:${SUPABASE_SERVICE_ROLE_KEY}" \
    --var "ENCRYPTION_KEY:${ENCRYPTION_KEY}" \
    --var "MANIFEST_HMAC_KEY:${MANIFEST_HMAC_KEY}" \
    --var "ADMIN_API_KEY:${ADMIN_API_KEY}" \
    --var "INVITE_CODE:${INVITE_CODE:-local-dev-invite}"
  exit 0
fi

if [[ "${MODE}" == "dry-run" ]]; then
  step "بناء تجريبي بدون نشر"
  ${WRANGLER} deploy --dry-run --outdir "${ROOT}/build/worker-bundle"
  ok "البريدل جاهز في build/worker-bundle/"
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. النشر إلى Cloudflare
# ---------------------------------------------------------------------------
step "النشر إلى Cloudflare"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  warn "CLOUDFLARE_API_TOKEN غير موجود — سأعتمد على جلسة wrangler login"
  ${WRANGLER} whoami >/dev/null 2>&1 || die "غير مسجّل الدخول. نفّذ: npx wrangler login"
else
  export CLOUDFLARE_API_TOKEN
fi
[[ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ]] && export CLOUDFLARE_ACCOUNT_ID

${WRANGLER} deploy --minify
ok "تم النشر"

# ---------------------------------------------------------------------------
# 5. دفع الأسرار إلى الـ Worker (تُخزَّن مشفّرة عند Cloudflare، لا في الكود)
# ---------------------------------------------------------------------------
step "دفع الأسرار إلى Worker"

for name in SUPABASE_URL SUPABASE_SERVICE_ROLE_KEY ENCRYPTION_KEY MANIFEST_HMAC_KEY ADMIN_API_KEY INVITE_CODE; do
  value="${!name:-}"
  if [[ -z "${value}" ]]; then
    warn "تخطّي ${name} (فارغ)"
    continue
  fi
  printf '%s' "${value}" | ${WRANGLER} secret put "${name}" >/dev/null
  ok "${name}"
done

# ---------------------------------------------------------------------------
# 6. فحص الصحة بعد النشر
# ---------------------------------------------------------------------------
step "فحص الصحة"

HEALTH_HOST="${PUBLIC_HOST:-}"
if [[ -z "${HEALTH_HOST}" ]]; then
  warn "PUBLIC_HOST غير معيّن في .env — تخطّي فحص الصحة"
else
  for attempt in 1 2 3 4 5; do
    if curl -fsS --max-time 10 "${HEALTH_HOST}/healthz" | grep -q '"ok":true'; then
      ok "الـ Worker يستجيب على ${HEALTH_HOST}"
      break
    fi
    if (( attempt == 5 )); then die "فشل فحص الصحة بعد 5 محاولات"; fi
    echo "      محاولة ${attempt} فشلت، إعادة بعد 8 ثوان…"
    sleep 8
  done

  CODE=$(curl -s -o /dev/null -w '%{http_code}' "${HEALTH_HOST}/v1/catalog" || echo "000")
  if [[ "${CODE}" == "403" ]]; then
    ok "البوابة تعمل — الكتالوج مرفوض بدون توكن (403 كما هو متوقع)"
  else
    warn "GET /v1/catalog أعاد ${CODE} بدل 403 — راجع إعدادات المسار"
  fi
fi

cat <<EOF

${C_OK}اكتمل النشر${C_OFF}

  لتشغيل البوابة على نطاقك، ارفع web/index.html إلى Cloudflare Pages
  أو إلى أي استضافة ثابتة، وحدّث CONFIG.API_BASE داخله.

EOF

#!/usr/bin/env bash
# 삼삼오오 운영 서버 상태 확인·복구 도구
# 사용: sudo bash scripts/server-ops.sh [status|recover]

set -uo pipefail

readonly COMPOSE_FILE="/app/docker-compose.yml"
readonly KUBECTL=(kubectl --kubeconfig=/etc/kubernetes/admin.conf)
readonly REQUIRED_CONTAINERS=(zookeeper kafka kafka-ui ccserver ccclient-web)
readonly REQUIRED_SERVICES=(nginx docker ai-blog-factory-blog.service ai-blog-factory-control.service)

if [[ "${EUID}" -ne 0 ]]; then
  exec sudo --preserve-env=PATH bash "$0" "$@"
fi

status=0

note() { printf '\n== %s ==\n' "$*"; }
ok() { printf 'OK   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; status=1; }

check_service() {
  local service="$1"
  if systemctl is-active --quiet "$service"; then
    ok "$service"
  else
    bad "$service is not running"
  fi
}

check_container() {
  local name="$1"
  if [[ "$(docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)" == "true" ]]; then
    ok "container $name"
  else
    bad "container $name is not running"
  fi
}

check_url() {
  local label="$1"
  local url="$2"
  local code
  code="$(curl --silent --show-error --location --output /dev/null --write-out '%{http_code}' --max-time 12 "$url" || true)"
  if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    ok "$label ($code)"
  else
    bad "$label returned HTTP ${code:-no response}"
  fi
}

check_kubernetes() {
  if ! "${KUBECTL[@]}" get node --no-headers >/dev/null 2>&1; then
    bad "Kubernetes API is unavailable"
    return
  fi

  local available
  available="$("${KUBECTL[@]}" -n samsam get deployment/web -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [[ "$available" == "1" ]]; then
    ok "Kubernetes Samsam deployment"
  else
    bad "Kubernetes Samsam deployment has ${available:-0} available replicas"
  fi
}

show_status() {
  note 'system services'
  local service
  for service in "${REQUIRED_SERVICES[@]}"; do check_service "$service"; done

  note 'Kafka chat containers'
  local container
  for container in "${REQUIRED_CONTAINERS[@]}"; do check_container "$container"; done

  note 'Kubernetes'
  check_kubernetes

  note 'public routes through Nginx'
  check_url 'Samsam' 'http://127.0.0.1/samsam/'
  check_url 'Kafka chat' 'http://127.0.0.1/web/'
  check_url 'Kafka UI' 'http://127.0.0.1/kafka/'
  check_url 'Blog' 'http://127.0.0.1/blog/'

  return "$status"
}

recover() {
  note 'starting host services'
  systemctl start docker
  systemctl start ai-blog-factory-blog.service ai-blog-factory-control.service
  nginx -t && systemctl reload nginx

  note 'starting Kafka chat stack'
  docker compose -f "$COMPOSE_FILE" up -d

  note 'checking Kubernetes'
  if ! "${KUBECTL[@]}" get node --no-headers >/dev/null 2>&1; then
    printf 'Kubernetes API is unavailable; restarting kubelet.\n'
    systemctl restart kubelet
    sleep 12
  fi

  local available
  available="$("${KUBECTL[@]}" -n samsam get deployment/web -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [[ "$available" != "1" ]]; then
    printf 'Restarting Samsam deployment.\n'
    "${KUBECTL[@]}" -n samsam rollout restart deployment/web
    "${KUBECTL[@]}" -n samsam rollout status deployment/web --timeout=120s
  fi

  status=0
  show_status
}

case "${1:-status}" in
  status) show_status ;;
  recover) recover ;;
  *)
    printf 'Usage: %s [status|recover]\n' "$0" >&2
    exit 2
    ;;
esac

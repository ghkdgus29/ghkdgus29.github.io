#!/usr/bin/env bash
# Remark42 설정과 .env를 홈서버로 보내고 컨테이너를 띄운다.
# 서버의 .env는 이 폴더의 .env로 덮어쓴다. 값은 항상 여기서 고친다.
# 사용법: HOMELAB_SSH=계정@tailscale_ip ./deploy.sh
set -euo pipefail

: "${HOMELAB_SSH:?HOMELAB_SSH=계정@tailscale_ip 형태로 지정해 주세요}"
REMOTE_DIR="${REMOTE_DIR:-hyun-blog}" # 서버 홈 디렉터리 기준

cd "$(dirname "$0")"

if [ ! -f .env ]; then
  echo ".env가 없습니다. .env.example을 복사해 값을 채운 뒤 다시 실행하세요." >&2
  exit 1
fi
chmod 600 .env # 나만 읽을 수 있게. scp -p가 이 권한을 서버에도 그대로 적용한다

ssh "$HOMELAB_SSH" "mkdir -p '$REMOTE_DIR'"
scp -p docker-compose.yml .env "$HOMELAB_SSH:$REMOTE_DIR/"

ssh "$HOMELAB_SSH" "REMOTE_DIR='$REMOTE_DIR' bash -s" <<'REMOTE'
set -euo pipefail
cd "$REMOTE_DIR"
docker compose config --quiet
docker compose pull
docker compose up -d
docker compose ps
REMOTE

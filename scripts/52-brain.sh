#!/usr/bin/env bash
# brain (личный vault) на Pi: bare-репо как origin для Mac, рабочая копия, telegram-mcp,
# 1Password CLI, таймеры синхронизации и ежедневного дайджеста. Источник правды по самим
# скриптам — ~/brain/scripts (этот шаг только раскладывает и включает).
set -Eeuo pipefail
source "${SHIBUYA_ROOT:?}/lib/common.sh"
require_root
ensure_dirs

USER_NAME="$(target_user)"
USER_HOME="$(target_home)"
UID_N="$(id -u "$USER_NAME")"
BARE="${USER_HOME}/git/brain.git"
WORK="${USER_HOME}/brain"
TOKEN="${USER_HOME}/.config/brain/op-token"
CURSOR="${USER_HOME}/.local/state/brain/tg-cursor.json"

# Почему bare-репо здесь, а не GitHub: в vault личные данные ~90 людей; так они
# остаются на своих машинах (Mac ⇄ Pi через Tailscale). Внешнего бэкапа нет — решено 2026-11-28.

section "1Password CLI"
if have op; then
  skip "op уже стоит: $(op --version)"
else
  add_apt_repo 1password \
    "https://downloads.1password.com/linux/keys/1password.asc" \
    "https://downloads.1password.com/linux/debian/$(dpkg --print-architecture) stable main"
  apt_install 1password-cli
fi

section "git: bare-репо и рабочая копия"
if as_user test -d "$BARE"; then skip "есть $BARE"; else
  as_user mkdir -p "$(dirname "$BARE")"
  as_user git init -q --bare -b main "$BARE" && ok "создан $BARE"
fi
if as_user test -d "$WORK/.git"; then
  skip "есть $WORK"
elif as_user git --git-dir="$BARE" rev-parse -q --verify main >/dev/null 2>&1; then
  as_user git clone -q "$BARE" "$WORK" && ok "склонирован $WORK"
else
  warn "bare-репо пуст — с Mac: git -C ~/brain remote add origin shibuya:git/brain.git && git -C ~/brain push -u origin main; потом этот шаг ещё раз"
fi

section "telegram-mcp"
if as_user test -x "$WORK/scripts/telegram-mcp/install.sh"; then
  as_user env PATH="${USER_HOME}/.local/bin:/usr/bin:/bin" bash "$WORK/scripts/telegram-mcp/install.sh" | tail -2
else
  warn "нет $WORK/scripts/telegram-mcp/install.sh — сначала рабочая копия"
fi

section "секрет и курсор"
if as_user test -s "$TOKEN"; then
  as_user chmod 600 "$TOKEN"; ok "токен service account на месте"
else
  warn "нет $TOKEN — с Mac: bash ~/brain/scripts/digest/pi-secrets.sh"
fi
as_user test -s "$CURSOR" && ok "курсор дайджеста на месте" \
  || warn "нет $CURSOR — с Mac: bash ~/brain/scripts/digest/pi-secrets.sh (копирует и курсор)"

section "systemd: синхронизация и дайджест"
write_user_file ".config/systemd/user/brain-sync.service" 0644 <<EOF
[Unit]
Description=brain: git pull/commit/push с Mac (bare-репо ~/git/brain.git)
[Service]
Type=oneshot
Environment=PATH=${USER_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/bin/bash ${WORK}/scripts/sync.sh
EOF
write_user_file ".config/systemd/user/brain-sync.timer" 0644 <<'EOF'
[Unit]
Description=brain: синхронизация каждые 10 минут
[Timer]
OnBootSec=3min
OnUnitActiveSec=10min
[Install]
WantedBy=timers.target
EOF
write_user_file ".config/systemd/user/brain-digest.service" 0644 <<EOF
[Unit]
Description=brain: ежедневный дайджест Telegram → vault + выжимка ботом hq
After=network-online.target
[Service]
Type=oneshot
Environment=PATH=${USER_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/bin/bash ${WORK}/scripts/digest/run.sh
TimeoutStartSec=1h
EOF
# 08:30 — после ночи, до таймшита в 09:00. Persistent: Pi лежал — догонит при первой возможности.
write_user_file ".config/systemd/user/brain-digest.timer" 0644 <<'EOF'
[Unit]
Description=brain: дайджест раз в день
[Timer]
OnCalendar=*-*-* 08:30
AccuracySec=5min
Persistent=true
[Install]
WantedBy=timers.target
EOF
# Автоответы в чатах из ~/brain/tracking/send-policy.md (решено 2026-11-28: Валя, Вадим).
# Раз в минуту; tick.py сам ждёт 5 мин моего молчания. Выключить: touch ~/.config/brain/autoreply.off
write_user_file ".config/systemd/user/brain-autoreply.service" 0644 <<EOF
[Unit]
Description=brain: автоответ от моего имени в разрешённых чатах
After=network-online.target
[Service]
Type=oneshot
Environment=PATH=${USER_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
WorkingDirectory=${WORK}
ExecStart=${USER_HOME}/.local/share/telegram-mcp/.venv/bin/python -I ${WORK}/scripts/autoreply/tick.py
TimeoutStartSec=15min
EOF
write_user_file ".config/systemd/user/brain-autoreply.timer" 0644 <<'EOF'
[Unit]
Description=brain: проверка автоответов раз в минуту
[Timer]
OnBootSec=2min
OnUnitInactiveSec=1min
AccuracySec=10s
[Install]
WantedBy=timers.target
EOF
# Бот brain (свой, не hq: в hq ответы считаются вердиктами по часам) принимает мои
# ответы на пинги автоответчика («да» / свой текст / «нет»). Долгий полинг getUpdates.
write_user_file ".config/systemd/user/brain-bot.service" 0644 <<EOF
[Unit]
Description=brain: бот для подтверждения ответов (getUpdates)
After=network-online.target
[Service]
Type=simple
Environment=PATH=${USER_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/bin/python3 -I ${WORK}/scripts/autoreply/bot.py
Restart=always
RestartSec=15
[Install]
WantedBy=default.target
EOF
chown -R "${USER_NAME}:${USER_NAME}" "${USER_HOME}/.config/systemd"

uctl() { as_user env XDG_RUNTIME_DIR="/run/user/${UID_N}" systemctl --user "$@"; }
if [ -d "/run/user/${UID_N}" ]; then
  uctl daemon-reload >/dev/null 2>&1 || true
  uctl enable --now brain-sync.timer >/dev/null 2>&1 && ok "brain-sync.timer включён" || warn "brain-sync.timer не включился"
  if as_user test -s "$TOKEN" && as_user test -s "$CURSOR" && as_user test -d "$WORK/.git"; then
    uctl enable --now brain-digest.timer >/dev/null 2>&1 && ok "brain-digest.timer включён" || warn "brain-digest.timer не включился"
  else
    warn "brain-digest.timer НЕ включаю: нет токена, курсора или рабочей копии"
  fi
  if as_user bash -c 'PATH=$HOME/.local/bin:/usr/bin:/bin OP_SERVICE_ACCOUNT_TOKEN=$(cat ~/.config/brain/op-token) op read op://brain-automation/telegram-mcp/bot_token' >/dev/null 2>&1; then
    uctl enable brain-bot.service >/dev/null 2>&1; uctl restart brain-bot.service >/dev/null 2>&1 \
      && ok "brain-bot.service запущен" || warn "brain-bot.service не запустился"
  else
    warn "brain-bot.service НЕ запускаю: нет bot_token (с Mac: bash ~/brain/scripts/autoreply/setup-bot.sh)"
  fi
  # автоответчик — только при своей сессии Pi и корпусе стиля
  if as_user test -s "$TOKEN" && as_user ls "${USER_HOME}/.local/state/brain/style/"*.md >/dev/null 2>&1 \
     && as_user bash -c 'PATH=$HOME/.local/bin:/usr/bin:/bin OP_SERVICE_ACCOUNT_TOKEN=$(cat ~/.config/brain/op-token) op read op://brain-automation/telegram-mcp/session_string_pi' >/dev/null 2>&1; then
    uctl enable --now brain-autoreply.timer >/dev/null 2>&1 && ok "brain-autoreply.timer включён" || warn "brain-autoreply.timer не включился"
  else
    uctl disable --now brain-autoreply.timer >/dev/null 2>&1 || true
    warn "brain-autoreply.timer НЕ включаю: нет session_string_pi в 1Password или корпуса стиля (~/.local/state/brain/style)"
  fi
else
  warn "нет /run/user/${UID_N} — после логина: systemctl --user enable --now brain-sync.timer brain-digest.timer"
fi

section "проверка"
echo "  ssh shibuya 'bash ~/brain/scripts/digest/run.sh --no-send'   # сухой прогон без Telegram"
echo "  systemctl --user list-timers 'brain-*'"

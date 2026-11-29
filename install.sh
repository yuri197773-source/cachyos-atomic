#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -eq 0 ]; then
  echo "❌ Запустите скрипт от обычного пользователя (без sudo). Он сам запросит пароль."
  exit 1
fi

echo ":: 1. Проверка Btrfs и EFI-раздела..."
if ! findmnt -n -o FSTYPE / | grep -q "btrfs"; then
  echo "❌ Ошибка: корневая файловая система не Btrfs!"
  exit 1
fi

ESP_PATH=$(findmnt -n -t vfat -o TARGET | head -n 1)
if [ -z "$ESP_PATH" ]; then
  echo "❌ Ошибка: не найден примонтированный EFI-раздел (vfat)!"
  exit 1
fi
echo "   ✓ Найден EFI-раздел: $ESP_PATH"

echo ":: 2. Установка atomic-upgrade и systemd-ukify..."
AUR_HELPER=$(command -v paru || command -v yay || true)
if [ -z "$AUR_HELPER" ]; then
  echo "❌ Ошибка: не найден yay или paru!"
  exit 1
fi
$AUR_HELPER -S --needed --noconfirm atomic-upgrade systemd-ukify

echo ":: 3. Настройка /etc/atomic.conf..."
KERNEL_NAME=$(pacman -Qq | grep -E "^linux-cachyos(-lts|-zen|-bore)?$" | head -n 1)
KERNEL_NAME=${KERNEL_NAME:-linux-cachyos}

# Берем текущие параметры ядра, очищая их от initrd, root и rootflags
CLEAN_CMDLINE=$(cat /proc/cmdline | sed -E 's/(initrd|root|rootflags)=[^ ]+//g' | xargs)
CLEAN_CMDLINE=${CLEAN_CMDLINE:-"quiet nowatchdog splash rw"}

sudo tee /etc/atomic.conf > /dev/null << EOF
# /etc/atomic.conf
ESP="$ESP_PATH"
KEEP_GENERATIONS=3
KERNEL_PKG="$KERNEL_NAME"
KERNEL_PARAMS="$CLEAN_CMDLINE"
SBCTL_SIGN=0
EOF

echo ":: 4. Настройка ядра и хука pacman..."
MACHINE_ID=$(cat /etc/machine-id)
sudo mkdir -p "$ESP_PATH/EFI/Linux" /etc/pacman.d/hooks

if [ -f "$ESP_PATH/$MACHINE_ID/$KERNEL_NAME/vmlinuz" ]; then
  sudo cp "$ESP_PATH/$MACHINE_ID/$KERNEL_NAME/vmlinuz" "$ESP_PATH/vmlinuz-$KERNEL_NAME"
  sudo cp "$ESP_PATH/$MACHINE_ID/$KERNEL_NAME/initramfs" "$ESP_PATH/initramfs-$KERNEL_NAME.img"
fi

sudo tee /etc/pacman.d/hooks/99-copy-cachyos-kernel.hook > /dev/null << EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Path
Target = usr/lib/modules/*/vmlinuz

[Action]
Description = Copying CachyOS kernel and initramfs to $ESP_PATH for atomic-upgrade...
When = PostTransaction
Exec = /bin/sh -c 'cp $ESP_PATH/$MACHINE_ID/$KERNEL_NAME/vmlinuz $ESP_PATH/vmlinuz-$KERNEL_NAME && cp $ESP_PATH/$MACHINE_ID/$KERNEL_NAME/initramfs $ESP_PATH/initramfs-$KERNEL_NAME.img'
EOF

echo ":: 5. Отключение конфликтующих сервисов Snapper / Limine..."
sudo systemctl disable --now limine-snapper-sync.service snapper-timeline.timer snapper-cleanup.timer 2>/dev/null || true
systemctl --user disable --now limine-snapper-notify.service 2>/dev/null || true

echo ":: 6. Настройка автообновления меню Limine..."
sudo tee /usr/local/bin/update-limine-atomic > /dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

CONF="/boot/limine.conf"
UKI_DIR="/boot/EFI/Linux"
[ -f "$CONF" ] || exit 0

awk '
  /^# BEGIN ATOMIC/ { skip=1; next }
  /^# END ATOMIC/ { skip=0; next }
  !skip { print }
' "$CONF" > "${CONF}.tmp"

mapfile -t EFIS < <(find "$UKI_DIR" -maxdepth 1 -name "arch-*.efi" -printf "%f\n" | sort -r)

if [ ${#EFIS[@]} -gt 0 ]; then
  BLOCK_FILE=$(mktemp)
  echo "# BEGIN ATOMIC" > "$BLOCK_FILE"
  for efi in "${EFIS[@]}"; do
    gen="${efi#arch-}"
    gen="${gen%.efi}"
    cat <<INNER >> "$BLOCK_FILE"
/Arch Atomic ($gen)
    protocol: efi_chainload
    path: boot():/EFI/Linux/$efi
INNER
  done
  echo "# END ATOMIC" >> "$BLOCK_FILE"

  awk -v bf="$BLOCK_FILE" '
    { print }
    /^wallpaper:/ {
      while ((getline line < bf) > 0) print line
      close(bf)
    }
  ' "${CONF}.tmp" > "$CONF"
  rm -f "$BLOCK_FILE"
else
  mv "${CONF}.tmp" "$CONF"
fi

rm -f "${CONF}.tmp"
echo ":: Limine menu updated (${#EFIS[@]} generations)."
EOF

sudo tee /usr/local/bin/atomic-upgrade > /dev/null << 'EOF'
#!/usr/bin/env bash
/usr/bin/atomic-upgrade "$@"
STATUS=$?
/usr/local/bin/update-limine-atomic
exit $STATUS
EOF

sudo tee /usr/local/bin/atomic-gc > /dev/null << 'EOF'
#!/usr/bin/env bash
/usr/bin/atomic-gc "$@"
STATUS=$?
/usr/local/bin/update-limine-atomic
exit $STATUS
EOF

sudo chmod +x /usr/local/bin/update-limine-atomic /usr/local/bin/atomic-upgrade /usr/local/bin/atomic-gc

if [ -f "$ESP_PATH/limine.conf" ]; then
  sudo sed -i 's/^default_entry: .*/default_entry: 1/' "$ESP_PATH/limine.conf"
  sudo sed -i 's/^remember_last_entry: .*/remember_last_entry: no/' "$ESP_PATH/limine.conf"
fi

echo ":: 7. Сборка первого атомарного поколения..."
sudo /usr/local/bin/atomic-upgrade

echo "✅ Установка завершена! Перезагрузите ПК, чтобы загрузиться в Arch Atomic."


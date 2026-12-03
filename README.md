# TG WS Proxy (Linux)

SOCKS5-прокси для Telegram Desktop. Устанавливается на Debian 12/13 или Ubuntu.

Версия для Windows https://github.com/SergeyNemo/tg-ws-proxy-console-Windows

## Требования

- Linux-сервер с root/sudo;
- интернет для `apt`, GitHub и `pip`.

## Установка

1. Скопируйте папку проекта на сервер.
2. Зайдите в папку.
3. Выдайте права скриптам:

```bash
chmod +x install.sh start-proxy.sh zapret/nfqws-run.sh zapret/autohunt.sh
```

3. Запустите установщик:

```bash
sudo ./install.sh
```

По умолчанию проект копируется в `/opt/tg-ws-proxy`. Установщик:

- ставит системные пакеты;
- собирает `nfqws` из `bol-van/zapret`;
- создаёт venv и ставит Python-зависимости;
- спрашивает IP, порт, логин и пароль и записывает их в `config/config.json`;
- ставит systemd-сервисы `zapret` и `tg-ws-proxy`, включает их в автозапуск
  и запускает;
- проверяет стратегию zapret и при необходимости подбирает её.

## После установки

Проверить сервисы:

```bash
systemctl status zapret tg-ws-proxy --no-pager
journalctl -u tg-ws-proxy -f
```

Настроить Telegram Desktop: **Настройки → Продвинутые → Тип соединения →
SOCKS5**. Хост — IP сервера, порт, логин и пароль — те, что заданы при установке.

## Запуск без systemd

```bash
sudo ./start-proxy.sh          # zapret + прокси
```

## Лицензия и авторство

- `tg-ws-proxy` — форк [Flowseal/tg-ws-proxy](https://github.com/Flowseal/tg-ws-proxy),
  автор Flowseal. Лицензия MIT.
- `zapret` (`nfqws`) — отдельный проект
  [bol-van/zapret](https://github.com/bol-van/zapret), автор bol-van.
  Лицензия MIT, Copyright (c) 2016-2024 bol-van. `nfqws` собирается из
  исходников zapret при установке.
- Изменения и доработки этого форка — MIT.

Полные тексты лицензий и уведомления: [LICENSE](LICENSE) и
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

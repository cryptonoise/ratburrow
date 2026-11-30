# RatBurrow
```bash
curl -fsSL https://raw.githubusercontent.com/cryptonoise/ratburrow/refs/heads/main/ratburrow.sh | sudo bash
```

Файлы репозитория (все лежат в корне, основной скрипт сам скачивает остальные):

| Файл | Назначение |
|---|---|
| `ratburrow.sh` | основной скрипт: меню, установка, откат, обновление |
| `rb-deploy.sh` | служебные скрипты RELAY и BACKEND (`make_scripts`) |
| `rb-prepare.sh` | «Подготовить сервер» |
| `rb-honeypot.sh` | генератор сайта-приманки |
| `speedtest.sh` | диагностика канала с клиента: задержки, потери, маршруты, масштабирование потоков, загрузка CPU серверов, сквозной тест цепочки; цветной отчёт, сводная оценка и файл speedtest_дата_время.txt в «Загрузках» |
| `changelog.md` | история изменений |

Версия `RB_PART_VERSION` в `rb-deploy.sh` и `rb-prepare.sh` должна совпадать с `RB_VERSION` в `ratburrow.sh`. Локальный запуск: положить все файлы в один каталог или задать `RB_PARTS_DIR`.

## Диагностика канала: speedtest.sh

Запускается на КЛИЕНТЕ (macOS или Linux), без параметров: сам спрашивает IP RELAY и (по желанию) BACKEND. Меряет задержки и потери до роутера, контрольных адресов, RELAY и BACKEND, строит маршруты (mtr), проверяет MTU пути, время TCP/TLS-соединений и сравнивает счётчики сетевой карты и TCP до и после теста. Каждая команда идёт под анимацией и показана в отчёте вместе с выводом. Отчёт и готовый текст обращения в поддержку хостинга (по-русски и по-английски) выводятся только в консоль, файлы не создаются.

```bash
curl -fsSL https://raw.githubusercontent.com/cryptonoise/ratburrow/refs/heads/main/speedtest.sh | sudo bash
```

# ЛР8. Наблюдаемость библиотеки

Задача #12. Новый фильтр «Вернуть сегодня» вызывает GET /api/loans?status=due_today. Учитываются текущая дата сервера, отсутствие возврата и область доступа читателя.

## Отдельный стенд на двух ВМ

На DB создайте закрытый файл .env (0600) с DB_IP и POSTGRES_PASSWORD. Разрешите вход на TCP 5548 и 9108 только с APP, остальные входящие соединения к ним должны блокироваться. На APP в .env задайте DB_IP, DATABASE_URL (БД library, пользователь library, порт 5548), SECRET_KEY, DEMO_LIBRARIAN_PASSWORD, DEMO_READER_PASSWORD, GRAFANA_PASSWORD, HTTP_PORT=127.0.0.1:8088 и RELEASE_IMAGE с тегом SHA. Генерируйте независимые случайные значения. Файлы .env в Git не добавлять.

На DB из корня проекта выполните `docker compose --env-file .env -p lab8 -f monitoring/db.yml up -d --wait`. На APP выполните следующие команды.

```bash
dc() { docker compose -p lab8 -f compose.release.yml "$@"; }
dc run --rm app1 python app.py migrate
# Только на пустом демонстрационном стенде
dc run --rm app1 python app.py init-demo
dc up -d --wait
docker compose --env-file .env -p lab8mon -f monitoring/app.yml up -d
curl -fsS localhost:8088/health
curl -fsS localhost:8088/version
```

Пробросьте 3008, 8088 и 9098 через SSH с локального компьютера. Grafana /d/library8, Prometheus /targets и /alerts. Анонимный доступ Grafana ограничен ролью Viewer на loopback. Для подключения к существующему staging после обновления образа задайте APP_NETWORK=library-stage_backend вместо lab8_backend. Узлы app1 и app2 опрашиваются напрямую. Один процесс Gunicorn с четырьмя потоками на реплику сохраняет общий реестр. Для общей БД берём max активных выдач. p95 исключает служебный трафик. При отказе БД число книг неизвестно (NaN).

## Диагностика

1. Сверить /version, /health, docker compose ps и Targets. Если up=1, а library_ready=0, процесс отвечает, но запрос к БД не проходит. Через 15 с срабатывает LibraryDatabaseUnavailable. При up=0 проверить DNS, сеть, порт и контейнер. TargetDown срабатывает через 20 с.
2. Найти X-Request-ID из заголовка в docker logs --since 5m нужной реплики. Сопоставить время UTC с событиями database_unavailable, 503 и графиком ошибок. Проверить на DB docker logs --tail 20 lab8-db-1 и docker exec lab8-db-1 pg_isready -p 5548 -U library. Если БД остановлена, выполнить docker start lab8-db-1. Не удалять том.
3. При неверной конфигурации восстановить рабочий .env из защищённой копии и проверить compose config -q. При отказе в доступе сверить владельца и режим файлов, роль пользователя и правила UFW. Не печатать окружение. При нехватке диска проверить df -h и docker system df, расширить диск либо удалить согласованные архивы. При OOM проверить docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}', лимит и график памяти. После исправления перезапустить только затронутый сервис.
4. Для плохого релиза вернуть предыдущий проверенный RELEASE_IMAGE и выполнить dc up -d --wait. Для staging запустить workflow_dispatch с предыдущим sha-тегом. Проверить обе реплики, вход, фильтр, отсутствие активного алерта и сохранность выдач. При утечке отозвать секрет, ограничить доступ к логам, устранить источник, проверить тест с маркером и выпустить заново.

## Приёмка

Локально запустить python -m unittest discover -s tests -v и node --test tests/test_ui.cjs. В PR дождаться Required CI, infra и независимого review. Защита master применяется к администраторам. При изменении защищённых путей нужен CODEOWNER. Публикация в GHCR и штатный деплой выполняются после push в master. Сборка ветки на учебной ВМ не подтверждает слияние.

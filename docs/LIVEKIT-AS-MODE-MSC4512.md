# LiveKit JWT Service 0.11+ и AS-режим (MSC4512)

## 1. Как это работает

`lk-jwt-service` регистрируется на homeserver как Application Service. Клиент
запрашивает токен через Synapse, а Synapse проксирует запрос в сервис через
MSC4512. MSC4502 позволяет сервису проверять членство пользователя в комнате.

Начиная с `lk-jwt-service 0.11.0`, Application Service — обязательный режим.
Отдельного standalone-режима и настройки `appservice_enabled` больше нет.
Поле `livekit_service_url` остаётся в transports для совместимости со старыми
клиентами, пока сам JWT Service включён.

Требования: Synapse 1.161+ и lk-jwt-service 0.11+. Версией образа управляет MDAD.

## 2. Включение через kit

### Новый сервер

Ответь `y` на вопрос про AS-режим в wizard и запусти `deploy.sh --full`.
Генератор запишет настройки и токены в `vars.yml`, а MDAD во время
`just install-all` создаст `<data_path>/livekit-jwt-service/registration.yaml`
и подключит её к Synapse.

### Уже развёрнутый сервер

```bash
bash tools/livekit-as-setup.sh
```

Скрипт обновляет `vars.yml` через PyYAML, сохраняет существующие токены, удаляет
legacy registration после успешного `install-all` и выполняет smoke-проверки.
Для проверки без применения используй `--dry-run`; `--skip-install` только
подготовит конфигурацию.

Post-deploy проверка без повторного Ansible:

```bash
bash tools/install-livekit-as.sh
```

### Содержимое vars.yml

```yaml
matrix_synapse_experimental_features_custom:
  msc4512_enabled: true
  msc4502_enabled: true

# Полный override: MDAD-default содержит только livekit_service_url.
matrix_synapse_matrix_rtc_transports:
  - type: livekit
    url: "{{ livekit_server_websocket_public_url }}"
    livekit_service_url: "{{ matrix_livekit_jwt_service_public_url }}"

matrix_livekit_jwt_service_appservice_registration_as_token: ...
matrix_livekit_jwt_service_appservice_registration_hs_token: ...

livekit_server_path_prefix: /livekit-server
```

Не добавляй `matrix_livekit_jwt_service_version`,
`matrix_livekit_jwt_service_appservice_enabled` или ручную
`matrix_synapse_app_service_config_files` для LiveKit.

## 3. Миграция со старой lk-as.yaml

`tools/update.sh` автоматически:

- переносит AS/HS-токены в настройки native registration;
- удаляет `appservice_enabled`, version override и отключённый healthcheck;
- убирает `/data/lk-as.yaml` из `matrix_synapse_app_service_config_files`,
  сохраняя остальные registrations.

Ручная миграция:

1. Сделай резервную копию `vars.yml` и `lk-as.yaml`.
2. Перенеси токены в `matrix_livekit_jwt_service_appservice_registration_*_token`.
3. Удали устаревшие overrides и legacy-путь из `app_service_config_files`.
4. Если в `matrix_livekit_jwt_service_environment_variables_extension` есть
   `LIVEKIT_AS_TOKEN`, `LIVEKIT_HS_TOKEN` и `LIVEKIT_HS_SERVER_NAME`, удали эти
   legacy-строки. В 0.11+ сервис читает registration от MDAD.
5. Выполни `just install-all`.
6. После успешного запуска Synapse удали
   `<data_path>/synapse/config/lk-as.yaml`. Удаление до `install-all` может
   оставить работающий старый конфиг без требуемого файла.

## 4. Проверка

```bash
systemctl is-active matrix-synapse matrix-livekit-jwt-service

curl -sS https://matrix.example.com/_matrix/federation/v1/version

# 200 или 401: endpoint работает; 401 без access token ожидаем.
curl -sS -o /dev/null -w '%{http_code}\n' \
  https://matrix.example.com/_matrix/client/unstable/org.matrix.msc4143/rtc/transports

# 400/401/403/500/501: запрос дошёл до JWT Service.
# 404 M_UNRECOGNIZED: MSC4512 или registration не подключены.
curl -sS -o /dev/null -w '%{http_code}\n' -X POST \
  -H 'Content-Type: application/json' -d '{}' \
  https://matrix.example.com/_matrix/client/unstable/io.element.msc4195/rtc/livekit/get_token
```

Логи MDAD смотри через journald, а не `docker logs`:

```bash
journalctl -fu matrix-synapse
journalctl -fu matrix-livekit-jwt-service
```

## 5. Типичные ошибки

### `proxy_prefix values must be unique ... rtc/livekit`

Synapse загрузил одновременно штатную registration MDAD и старую
`/data/lk-as.yaml`. Удали legacy-путь из `app_service_config_files`, примени
`just install-all`, затем удали старый файл. Подробнее:
`docs/TROUBLESHOOTING.md`, раздел 8.

### `502 Unable to verify room membership`

Проверь `msc4502_enabled: true` и `msc4512_enabled: true` в
`matrix_synapse_experimental_features_custom`, затем повтори `just install-all`.

### Контейнер не может прочитать registration

Проверь наличие `<data_path>/livekit-jwt-service/registration.yaml` и обе
переменные `matrix_livekit_jwt_service_appservice_registration_*_token` в
`vars.yml`. Не создавай вторую registration вручную.

## 6. Откат

```bash
bash tools/livekit-as-setup.sh --uninstall
```

Или вручную задай в `vars.yml`:

```yaml
matrix_livekit_jwt_service_enabled: false
```

Затем выполни `just install-all`. В 0.11+ нельзя отключить только AS-режим и
оставить standalone JWT Service, поэтому звонки через LiveKit перестанут работать.

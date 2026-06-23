# Стек телеметрии Claude Code: OTel + Prometheus + Loki + Grafana

Развёртывание стека сбора телеметрии Claude Code на отдельном чистом сервере. Keycloak
считается уже развёрнутым на своём сервере ([`02-keycloak.md`](02-keycloak.md)).

Все конфиги лежат в каталоге [`monitoring/`](../monitoring/) этого репозитория — создавать
их вручную не нужно. Документ описывает порядок действий и ссылается на файлы.

## Архитектура

```
 Машины разработчиков                      Сервер мониторинга (Docker Compose)
┌──────────────────────┐        ┌──────────────────────────────────────────┐
│ Claude Code          │        │  nginx (TLS, :80/:443)                     │
│  managed-settings:   │  HTTPS │     ├── otel-collector :4318 (OTLP/HTTP)   │
│   OTLP http/protobuf ─┼────────┼────▶│      auth: статический Bearer-токен  │
│   Bearer-токен        │ Bearer │     │        ├─ metrics → Prometheus (RW)  │
└──────────────────────┘        │     │        └─ logs    → Loki (OTLP)       │
                                │     ├── Prometheus  (TSDB метрик, 90d)      │
 Браузер (дашборды)             │     ├── Loki        (хранилище событий)     │
┌──────────────────────┐  OIDC  │     └── Grafana (generic_oauth ← Keycloak)  │
│ Grafana login ───────┼────────┼────────▶ datasources: Prometheus + Loki     │
└──────────────────────┘        └──────────────────────────────────────────┘
```

Две независимые роли защиты:
1. **Приём OTLP** защищён **статическим Bearer-токеном** (`bearertokenauth` в коллекторе) —
   кто знает токен, тот может слать телеметрию. Простой и надёжный вариант.
2. **Вход в Grafana** — через Keycloak (`generic_oauth`, authorization code), маппинг
   групп Keycloak → роли Grafana.

Идентичность конкретного разработчика в данных берётся из `user.email` / `user.account_uuid`
(Claude Code проставляет их при OAuth-входе), а Bearer-токен защищает **транспорт**.

---

## Шаг 1. Базовая настройка сервера

Пройдите [`01-debian-docker-base.md`](01-debian-docker-base.md): DNS-записи `grafana` и
`otel`, обновление системы, Docker, файрвол, пользователь `monitoring` и каталог
`/opt/monitoring`.

Конфиги стека (создавать не нужно, лежат в репозитории):
- [`monitoring/docker-compose.yml`](../monitoring/docker-compose.yml) — весь стек.
- [`monitoring/otel-collector/config.yaml`](../monitoring/otel-collector/config.yaml) — приём OTLP с проверкой Bearer-токена, метрики → Prometheus, логи → Loki.
- [`monitoring/prometheus/prometheus.yml`](../monitoring/prometheus/prometheus.yml) — приём remote write.
- [`monitoring/loki/loki-config.yaml`](../monitoring/loki/loki-config.yaml) — single-binary, retention 90 дней.
- [`monitoring/grafana/provisioning/datasources/datasources.yaml`](../monitoring/grafana/provisioning/datasources/datasources.yaml) — датасорсы Prometheus + Loki с фиксированными UID (чтобы импортированные дашборды цеплялись к ним без правок).
- [`monitoring/nginx/templates/monitoring.conf.template`](../monitoring/nginx/templates/monitoring.conf.template) — два vhost (`grafana.` и `otel.`), один SAN-сертификат; OTLP-эндпоинт принимает только POST на `/v1/metrics` и `/v1/logs`.

## Шаг 2. Keycloak — создать клиента `grafana`

Выполняется на **Keycloak-сервере** (см. [`02-keycloak.md`](02-keycloak.md)), в рабочем
realm (не `master`). Нужен один клиент и один client scope.

### 2.1. Клиент `grafana` (authorization code — вход пользователей)

1. *Clients → Create client*
2. **Client type**: OpenID Connect
3. **Client ID**: `grafana`
4. **Client authentication**: On (confidential)
5. **Authentication flow**: Standard flow (остальные — off)
6. **Valid redirect URIs**: `https://grafana.example.com/login/generic_oauth`
7. **Web origins**: `https://grafana.example.com`
8. Save → вкладка **Credentials** → скопировать **Client secret** (пойдёт в `GRAFANA_CLIENT_SECRET`)

> **Не добавляйте здесь отдельный Group Membership-маппер.** Claim `groups` в токен кладёт
> отдельный client scope `groups` (см. 2.2) — этого достаточно. Если завести **второй**
> маппер с тем же claim `groups` прямо в `grafana-dedicated`, у него по умолчанию **Full
> group path: On** → в токене окажется `/grafana-admin` вместо `grafana-admin`. Тогда
> `role_attribute_path` не сматчится, и пользователь молча получит **Viewer**. Источник
> claim `groups` должен быть ровно один.

### 2.2. Client scope `groups`

Keycloak не отдаёт группы автоматически — нужен отдельный scope.

1. *Client Scopes → Create client scope* → **Name**: `groups`, **Type**: Optional → Save
2. Вкладка **Mappers → Add mapper → By configuration** → тип **Group Membership**:
   - **Name**: groups
   - **Token Claim Name**: `groups`
   - **Full group path**: Off (иначе в токене будет `/grafana-admin` вместо `grafana-admin`)
   - Add to ID token / access token / userinfo: **On** → Save
3. *Clients → grafana → Client scopes → Add client scope* → выбрать `groups` → **Optional**

### 2.3. Группы пользователей

1. *Groups → Create group* → `grafana-admin` → Save
2. *Groups → Create group* → `grafana-editor` → Save (опционально)
3. *Users → (свой юзер) → Groups → Join Group* → выбрать `grafana-admin`

Маппинг групп → ролей задан в
[`monitoring/docker-compose.yml`](../monitoring/docker-compose.yml)
(`GF_AUTH_GENERIC_OAUTH_ROLE_ATTRIBUTE_PATH`):
- `grafana-admin` → **Admin**
- `grafana-editor` → **Editor**
- остальные → **Viewer**

### 2.4. Что забрать для `.env`

| Переменная              | Где взять                                         |
| ----------------------- | ------------------------------------------------- |
| `KEYCLOAK_URL`          | базовый URL, напр. `https://auth.example.com`     |
| `KC_REALM`              | имя рабочего realm                                |
| `GRAFANA_CLIENT_SECRET` | вкладка Credentials клиента `grafana`             |

## Шаг 3. Разложить файлы и заполнить `.env`

Скопируйте каталог `monitoring/` на сервер в `/opt/monitoring` (Шаг 5 базового дока), затем:

```bash
cd /opt/monitoring
cp .env.example .env
openssl rand -hex 32         # для OTEL_BEARER_TOKEN
openssl rand -base64 32      # для GF_SECURITY_SECRET_KEY
$EDITOR .env                 # вписать домены, Keycloak, секреты
```

Что заполнить — комментарии в [`monitoring/.env.example`](../monitoring/.env.example):
домены, `ACME_EMAIL`, `KEYCLOAK_URL`, `KC_REALM`, `GRAFANA_CLIENT_SECRET` (Шаг 2.4),
`OTEL_BEARER_TOKEN`, `GF_SECURITY_SECRET_KEY`.

## Шаг 4. Запуск

```bash
cd /opt/monitoring
set -a; . ./.env; set +a
./init-letsencrypt.sh
```

## Шаг 5. Проверка

```bash
docker compose ps                      # все сервисы running
docker compose logs -f otel-collector  # нет ошибок auth
docker compose logs -f grafana         # нет ошибок OAuth
```

**OTLP-auth.** Загрузить переменные и проверить:

```bash
set -a; . /opt/monitoring/.env; set +a

# без токена — должен вернуть 401
curl -s -o /dev/null -w "%{http_code}" -X POST https://otel.example.com/v1/metrics

# с токеном — 200 или 400 (400 = auth прошёл, тело пустое)
curl -s -o /dev/null -w "%{http_code}" \
  -H "Authorization: Bearer ${OTEL_BEARER_TOKEN}" \
  -H "Content-Type: application/x-protobuf" \
  -X POST https://otel.example.com/v1/metrics
```

> Если `401` с токеном — проверь, что `OTEL_BEARER_TOKEN` в `.env` совпадает с тем, что
> коллектор реально использует, и что он перезапущен после изменений (`docker compose up -d`).

**Grafana-вход.** Открыть `https://grafana.example.com` → «Sign in with Keycloak» → войти
под пользователем из группы `grafana-admin`. Затем **Administration → Users and access →
Users**: если раздел доступен — группа из Keycloak унаследовалась корректно. После этого
смените пароль дефолтной учётки `admin` (по умолчанию `admin:admin`) или удалите её.

> Если группа не унаследовалась — перепроверьте Шаг 2 или временно зайдите через
> `admin:admin` и поменяйте роль своего пользователя вручную.

После того как вход через Keycloak подтверждён, в
[`monitoring/docker-compose.yml`](../monitoring/docker-compose.yml) можно выставить
`GF_AUTH_DISABLE_LOGIN_FORM: "true"` → форма admin:admin исчезнет, останется только
вход через Keycloak.

---

## Шаг 6. Настройка Claude Code на машинах разработчиков

Шаблон лежит в
[`monitoring/claude-code/managed-settings.example.json`](../monitoring/claude-code/managed-settings.example.json).
Скопируйте его в `managed-settings.json` и подставьте `OTEL_BEARER_TOKEN` (тот же, что в
`.env` на сервере). Значения из `env`-блока managed-settings пользователь переопределить
не может.

Пути по ОС:
- **macOS**: `/Library/Application Support/ClaudeCode/managed-settings.json`
- **Linux**: `/etc/claude-code/managed-settings.json`
- **Windows**: `C:\ProgramData\ClaudeCode\managed-settings.json`

> Endpoint без порта — коллектор за nginx на стандартном 443. Протокол — `http/protobuf`,
> не `grpc`. `OTEL_METRICS_INCLUDE_SESSION_ID: "true"` нужен для панелей со счётом сессий
> (лейбл `session_id`); цена — рост кардинальности (каждая сессия плодит временные ряды).
> Для команды на десятки человек терпимо.

## Шаг 7. Импортировать дашборд

**Через UI:** Grafana → **Dashboards → New → Import → Upload dashboard JSON file** →
выбрать ваш `claude-code.json` → датасорс Prometheus → **Import**. UID датасорса уже
`prometheus`, панели подхватятся сразу.

---

## Справочник метрик Claude Code (в Prometheus)

Как метрики называются **в Prometheus** (после `prometheusremotewrite`: точки → `_`, плюс
суффиксы типа/единицы). Все перечисленные — **счётчики** (`_total`), запрашиваются через
`rate()`/`increase()`, иначе увидишь монотонно растущую линию.

| Метрика (Prometheus) | Что | Ключевые лейблы |
| --- | --- | --- |
| `claude_code_token_usage_tokens_total` | израсходованные токены | `type` (input/output/cacheRead/cacheCreation), `model` |
| `claude_code_active_time_seconds_total` | активное время, сек | — |
| `claude_code_lines_of_code_count_total` | изменённые строки | `type` (added/removed) |
| `claude_code_code_edit_tool_decision_total` | решения по правкам | `decision` (accept/reject), `tool_name` |
| `claude_code_session_count_total` | старт сессии CLI | — |
| `claude_code_commit_count_total` | git-коммиты через Claude Code | — |
| `claude_code_pull_request_count_total` | созданные PR | — |

> Первые четыре строки подтверждены дашбордом. Имена `session_count`, `commit_count`,
> `pull_request_count` приведены по конвенции — если запрос пустой, сверь точное имя и
> суффикс единицы в **Explore**.

Общие лейблы атрибуции (на всех метриках): `user_email`, `user_account_uuid`,
`organization_id`, `terminal_type`, плюс заданные в `OTEL_RESOURCE_ATTRIBUTES`.

PromQL-шпаргалка:

```promql
# input-токены в минуту
sum(rate(claude_code_token_usage_tokens_total{type="input"}[$__rate_interval])) * 60

# токены по моделям
sum by (model) (rate(claude_code_token_usage_tokens_total[$__rate_interval])) * 60

# токены по пользователям за период (топ)
sort_desc(sum by (user_email) (increase(claude_code_token_usage_tokens_total{type=~"input|output"}[$__range])))

# активных пользователей за период (кто потратил хоть сколько-то токенов)
count(count by (user_email) (increase(claude_code_token_usage_tokens_total[$__range]) > 0))

# accept rate инструмента правок, %
100 * sum(increase(claude_code_code_edit_tool_decision_total{decision="accept"}[$__range]))
    / sum(increase(claude_code_code_edit_tool_decision_total[$__range]))

# строки кода добавлено за период
sum(increase(claude_code_lines_of_code_count_total{type="added"}[$__range]))

# строки кода по типу — added и removed разом (удобно таблицей)
sum by (type) (increase(claude_code_lines_of_code_count_total[$__range]))

# активное время по пользователям
sum by (user_email) (rate(claude_code_active_time_seconds_total[$__rate_interval]))
```

Макросы Grafana: `$__rate_interval` (для `rate()`), `$__range` (длина периода, для
`increase(...[$__range])`).

> **Лейбл пользователя — `user_email`.** Официальный дашборд Anthropic группирует по
> `user_id` (хотя их же гайд использует `user_email`); если возьмёте оттуда панель —
> замените `user_id` на `user_email`, иначе она будет пустой на ваших данных.

> События (`claude_code.user_prompt`, `claude_code.api_request`, `claude_code.tool_result`
> и др.) идут не в Prometheus, а в **Loki** (OTLP logs) — смотреть через датасорс **Loki**
> (LogQL), напр. `{service_name="claude-code"}`.

---

## Траблшутинг

- **`401` от коллектора с токеном** — `OTEL_BEARER_TOKEN` в `.env` не совпадает с тем, что
  у клиента, либо коллектор не перезапущен после правки.
- **`grpc` + динамические заголовки не работают** — используйте `http/protobuf` (так и
  настроено в managed-settings).
- **Пустые панели на другом инстансе** — датасорс в JSON дашборда не `uid: prometheus`.
- **Монотонно растущая линия вместо скорости** — метрика-счётчик не обёрнута в
  `rate()`/`increase()`.
- **Проверить, уходят ли метрики с машины разработчика** — временно добавить в
  `settings.json`: `"OTEL_LOG_RAW_API_BODIES": "file:/путь/к/otel-bodies"` и посмотреть дамп.

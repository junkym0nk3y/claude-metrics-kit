# claude-metrics-kit

Готовый к развёртыванию набор для self-hosted телеметрии **Claude Code**: метрики (токены,
стоимость, строки кода, коммиты, активное время) и события (промпты, tool-вызовы,
API-запросы) собираются с машин разработчиков, хранятся и визуализируются у себя, доступ —
через **Keycloak SSO**.

Два независимых сервера:

| Сервер         | Что крутит                                                  | Каталог          |
| -------------- | ---------------------------------------------------------- | ---------------- |
| **Keycloak**   | Keycloak + Postgres + nginx + certbot                      | [`keycloak/`](keycloak/)     |
| **Мониторинг** | OTel Collector + Prometheus + Loki + Grafana + nginx + certbot | [`monitoring/`](monitoring/) |

Конфиги **уже лежат в репозитории** — документация на них ссылается, а не диктует
создавать руками. Секреты держатся в `.env` (не коммитится); в репозитории — только
`.env.example` с плейсхолдерами.

## Архитектура

```
 Машины разработчиков        Сервер мониторинга              Сервер Keycloak
┌──────────────────┐        ┌──────────────────────┐        ┌──────────────────┐
│ Claude Code      │  OTLP  │ nginx → otel-collector│        │ nginx → keycloak  │
│ managed-settings ─┼───────▶│   (Bearer-токен)     │        │      → postgres   │
│  + Bearer-токен  │ HTTPS  │     ├─ Prometheus     │        └────────▲─────────┘
└──────────────────┘        │     └─ Loki           │                 │ OIDC
                            │   Grafana ────────────┼─────────────────┘ (вход)
 Браузер ───── OIDC ───────▶│   (вход через Keycloak)│
                            └──────────────────────┘
```

- Приём OTLP защищён **статическим Bearer-токеном** (расшаривается команде через
  managed-settings).
- Вход в Grafana — через **Keycloak** (`generic_oauth`, группы → роли).
- Тот же Keycloak используется для **SSO в Claude** (SAML) — см. [`docs/02-keycloak.md`](docs/02-keycloak.md).

## Структура репозитория

```
claude-metrics-kit/
├── docs/
│   ├── 01-debian-docker-base.md   # база: Debian + Docker + ufw + TLS (общая для обоих серверов)
│   ├── 02-keycloak.md             # Keycloak-сервер
│   └── 03-telemetry.md            # сервер мониторинга
├── keycloak/                      # → копируется в /opt/keycloak
│   ├── docker-compose.yml
│   ├── .env.example
│   ├── init-letsencrypt.sh
│   └── nginx/templates/keycloak.conf.template
└── monitoring/                    # → копируется в /opt/monitoring
    ├── docker-compose.yml
    ├── .env.example
    ├── init-letsencrypt.sh
    ├── otel-collector/config.yaml
    ├── prometheus/prometheus.yml
    ├── loki/loki-config.yaml
    ├── grafana/provisioning/datasources/datasources.yaml
    ├── nginx/templates/monitoring.conf.template
    └── claude-code/managed-settings.example.json   # шаблон для машин разработчиков
```

## Порядок развёртывания

1. **База на каждом сервере** — [`docs/01-debian-docker-base.md`](docs/01-debian-docker-base.md)
   (DNS, Docker, файрвол, пользователь, принцип TLS).
2. **Keycloak** — [`docs/02-keycloak.md`](docs/02-keycloak.md). Поднять первым: вход в
   Grafana зависит от него.
3. **Мониторинг** — [`docs/03-telemetry.md`](docs/03-telemetry.md). Создать в Keycloak
   клиента `grafana`, поднять стек, проверить приём телеметрии.
4. **Машины разработчиков** — разложить `managed-settings.json` (Шаг 6 телеметрии).

Каждый сервер по сути: скопировать каталог в `/opt/<service>` → `cp .env.example .env` и
заполнить → `./init-letsencrypt.sh`.

> **Домены.** Везде используются плейсхолдеры `auth.example.com`, `grafana.example.com`,
> `otel.example.com`. Реальные значения задаются **только** в `.env` каждого сервера —
> nginx-шаблоны параметризованы через `envsubst`, трогать их не нужно.

## Требования к серверам (sizing)

Телеметрия Claude Code — **низкий объём данных** (метрики каждые 60 с, события — короткие
JSON). Тяжёлый только Keycloak (JVM). Главный рычаг экономии — **переиспользовать уже
существующий Keycloak**, если он есть.

| Сценарий                                            | Ресурсы сервера мониторинга             |
| --------------------------------------------------- | --------------------------------------- |
| Keycloak уже есть, команда ≤ ~15                    | 2 vCPU · 4 GB RAM · 40–60 GB SSD        |
| Keycloak поднимаем сами / команда до ~50            | 4 vCPU · 8 GB RAM · 80–120 GB SSD       |

Что двигает цифры:
- **Диск** — в основном ретеншн логов Loki. При настройках приватности по умолчанию (без
  `OTEL_LOG_USER_PROMPTS` / `OTEL_LOG_TOOL_DETAILS`) события мелкие → единицы–десятки GB
  за 90 дней. Включаете аудит — переводите Loki на объектное хранилище (S3/MinIO).
- **Кардинальность метрик** — `OTEL_METRICS_INCLUDE_SESSION_ID` множит ряды по сессиям.
  В этом ките включён (`true`) ради панелей со счётом сессий; для крупной команды можно
  выключить.
- **CPU/сеть** — практически не нагружаются.

## Источники

- [Claude Code — monitoring usage](https://code.claude.com/docs/en/monitoring-usage)
- [anthropics/claude-code-monitoring-guide](https://github.com/anthropics/claude-code-monitoring-guide)

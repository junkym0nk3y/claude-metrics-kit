# Keycloak на отдельном сервере (Debian + nginx + certbot)

Установка **standalone Keycloak** на чистый Debian-сервер за nginx с TLS от Let's Encrypt.
Отдельная инсталляция: свой сервер, свои контейнеры, свой домен. Используется как
провайдер идентичности — вход в Grafana (см. [`03-telemetry.md`](03-telemetry.md)) и SSO в
Claude.

Версия на момент написания — **Keycloak 26.5** (Quarkus-дистрибутив).

Все конфиги лежат в каталоге [`keycloak/`](../keycloak/) этого репозитория и создавать их
вручную не нужно — документ только описывает порядок действий и ссылается на файлы.

## Архитектура

```
auth.example.com ──▶ nginx (TLS, :80/:443) ──▶ keycloak:8080 ──▶ postgres:5432
                         ▲
                      certbot (выпуск + автопродление сертификата)
```

Четыре контейнера: `nginx`, `keycloak`, `postgres`, `certbot`
([`keycloak/docker-compose.yml`](../keycloak/docker-compose.yml)). Наружу открыты только
80/443 (nginx). Postgres и Keycloak портов наружу не имеют — доступны только внутри
docker-сети.

---

## Шаг 1. Базовая настройка сервера

Пройдите [`01-debian-docker-base.md`](01-debian-docker-base.md): DNS-запись `auth`,
обновление системы, Docker, файрвол, пользователь `keycloak` и каталог `/opt/keycloak`.

Файлы, описывающие механику TLS и nginx, лежат в репозитории:
- [`keycloak/nginx/templates/keycloak.conf.template`](../keycloak/nginx/templates/keycloak.conf.template) — два vhost (редирект 80→443 и прокси на `keycloak:8080`), увеличенные буферы под крупные заголовки Keycloak.
- [`keycloak/init-letsencrypt.sh`](../keycloak/init-letsencrypt.sh) — разовый выпуск сертификата (как работает — Шаг 6 базового дока).

## Шаг 2. Разложить файлы и заполнить `.env`

Скопируйте каталог `keycloak/` на сервер в `/opt/keycloak` (см. Шаг 5 базового дока), затем:

```bash
cd /opt/keycloak
cp .env.example .env
openssl rand -base64 24      # для KC_DB_PASSWORD
openssl rand -base64 24      # для KC_ADMIN_PASSWORD
$EDITOR .env                 # вписать домен, email и пароли
```

Что заполнить — комментарии в [`keycloak/.env.example`](../keycloak/.env.example):
`KC_DOMAIN`, `ACME_EMAIL`, `KC_DB_PASSWORD`, `KC_ADMIN_PASSWORD`.

## Шаг 3. Запуск

Скрипт сам поднимет весь стек и выпустит сертификат:

```bash
cd /opt/keycloak
set -a; . ./.env; set +a      # подхватить KC_DOMAIN и ACME_EMAIL
./init-letsencrypt.sh
```

Проверка:

```bash
docker compose ps
docker compose logs -f keycloak    # дождись "Running the server"
```

Открыть `https://auth.example.com` → валидный сертификат, страница Keycloak.

## Шаг 4. Проверить автопродление

```bash
docker compose run --rm certbot renew --dry-run
```

`Congratulations, all simulated renewals succeeded` — продление настроено верно.

---

## Шаг 5. Первый вход и постоянный админ

1. Открыть `https://auth.example.com` → **Administration Console**.
2. Войти под `KC_ADMIN` / `KC_ADMIN_PASSWORD` (из `.env`).
3. Завести постоянного админа в realm `master`. В современном Keycloak пароль и роль
   задаются **не** на форме создания, а отдельными вкладками:
   1. *Users → Add user* → указать **Username** → **Create**.
   2. Вкладка **Credentials → Set password** → пароль, **Temporary = Off** → Save.
   3. Вкладка **Role mapping → Assign role** → фильтр **Filter by realm roles** →
      отметить роль **`admin`** → Assign.
4. Выйти и войти под новым админом — проверить доступ.
5. Убрать bootstrap-креды: удалить строки `KC_BOOTSTRAP_ADMIN_USERNAME` /
   `KC_BOOTSTRAP_ADMIN_PASSWORD` из
   [`keycloak/docker-compose.yml`](../keycloak/docker-compose.yml) (не из `.env` — там они
   называются `KC_ADMIN`/`KC_ADMIN_PASSWORD` и просто перестанут использоваться) →
   `docker compose up -d`. Bootstrap-креды действуют только пока в системе нет ни одного
   админа, так что спешить не обязательно.

## Шаг 6. Realm и пользователи

Пользователей и интеграции держат в **отдельном realm**, не в `master` (`master` нужен
только для администрирования самого Keycloak).

1. Слева вверху выпадашка realm → **Create realm** → имя (напр. `company`) → **Create**.
2. **Users → Add user** → указать **Username** (и email) → **Create**.
3. Вкладка **Credentials → Set password** → пароль, **Temporary = Off** → Save.
4. (опц.) Роли/группы — вкладки **Role mapping** / **Groups**, если нужно разграничивать доступ.

Чтобы люди регистрировались сами: **Realm settings → Login → User registration = On** —
на странице входа появится ссылка регистрации.

> Этот realm дальше используется и для входа в Grafana, и для SSO в Claude. Его имя нужно
> будет указать в `KC_REALM` при настройке стека мониторинга.

---

## SSO в Claude (через Keycloak, SAML)

Claude (планы **Team** и **Enterprise**) поддерживает вход через внешний IdP. Под капотом
Anthropic использует **WorkOS**, и его мастер настройки (в админке Claude: *Settings →
Organization → Authentication → Set up SSO*) ведёт по **SAML**-сценарию, выдавая готовые
значения для копипасты. Источник истины по точным URL/ID — этот мастер; ниже —
соответствие его шагов стороне Keycloak.

> ⚠️ Важно: **Client ID для SAML-клиента задаёт WorkOS** (это SP Entity ID), а не
> произвольная строка. Бери его прямо из мастера (вид `e8VY0H4p…`).

**Шаг 1 — создать SAML-клиента в Keycloak** (в рабочем realm, напр. `company`):

1. *Clients → Create client* → **Client type: SAML**.
2. **Client ID** — вставить значение из мастера WorkOS (НЕ придумывать своё).
3. **Name** — любое понятное, напр. `Anthropic`. → **Next**.
4. На шаге **Login settings** вставить из мастера в оба поля:
   - **Valid Redirect URIs**: `https://auth.workos.com/sso/saml/acs/<client-id>`
   - **Master SAML Processing URL**: тот же `https://auth.workos.com/sso/saml/acs/<client-id>`
5. **Save**.

**Шаг 2 — атрибуты и NameID** (дальше по мастеру): добавить клиенту mapper'ы, чтобы в
SAML-ответе уезжали `email`, `firstName`, `lastName`, а **Name ID format** был `email`.
*Clients → (клиент) → Client scopes → …-dedicated → Add mapper* (готовые «User Property»:
email/given name/family name).

**Шаг 3 — отдать WorkOS метаданные IdP**: мастер попросит либо метаданные Keycloak, либо
SSO URL + сертификат. Метаданные realm отдаются по
`https://auth.example.com/realms/company/protocol/saml/descriptor`
(SSO URL: `https://auth.example.com/realms/company/protocol/saml`).

**Шаг 4 — тест входа** кнопкой в мастере, затем реальным пользователем realm'а.

> Точные надписи/порядок шагов в мастере WorkOS могут меняться — ориентируйся на правило:
> SP-данные (Client ID, ACS/Redirect URL) **берёшь из мастера → в Keycloak**, а метаданные
> IdP (descriptor/cert) **отдаёшь из Keycloak → в мастер**.

### Требования к пользователям для SSO

Claude находит/создаёт аккаунт **по email** из SAML-ответа Keycloak. Вход сработает,
только если совпадают три вещи:

1. У юзера в Keycloak заполнен реальный **Email**.
2. Домен этого email **верифицирован** в Claude (настройки организации).
3. SAML-клиент Keycloak реально **отправляет** email (и имя) — мапперы из раздела выше.

**Как заводить юзера под SSO:**

- **Email** — обязателен, на верифицированном в Claude домене (это ключ матчинга).
- **Email verified = On** — иначе Keycloak затребует подтверждение почты.
- **Username = email** — удобнее всего включить на уровне realm:
  *Realm settings → Login →* **Email as username = On**, **Login with email = On**.
- **First name / Last name** — заполнить (уедут как `given_name` / `family_name`).
- **Пароль** — обязателен (Keycloak здесь сам IdP): *Credentials → Set password*.
  **Temporary = Off** — вход сразу; On — смена при первом заходе.
- **Required user actions** — для гладкого входа **оставить пустым**.

**Чек-лист «чтобы пропускало»:**

- [ ] В Claude домен верифицирован, настроен JIT/provisioning (авто-создание при первом
      входе либо предварительное приглашение — в настройках SSO Claude).
- [ ] SAML-клиент Keycloak шлёт `email` (+ имя), **NameID format = email**.
- [ ] У юзера: Email на верном домене, **Email verified = On**, задан пароль,
      Required actions пусто.

Если галочки стоят, а вход не идёт — посмотри в WorkOS, какие атрибуты реально прислал
Keycloak (частая причина — email-маппер не отдаёт email).

> Отдельный админ под realm не нужен: админ из `master` управляет всеми realm'ами.
> Делегировать управление конкретным realm можно, выдав юзеру client-роль `realm-admin`
> (клиент `realm-management`).

---

## Обслуживание

- **Обновление Keycloak:** сменить тег `26.5` на новый в
  [`keycloak/docker-compose.yml`](../keycloak/docker-compose.yml) →
  `docker compose pull && docker compose up -d`. Перед мажорным апгрейдом — бэкап БД.
- **Бэкап БД** (самое важное):
  ```bash
  docker compose exec postgres pg_dump -U keycloak keycloak > kc_$(date +%F).sql
  ```
  Также беречь тома `certbot-etc` (сертификаты) и сам `.env`.
- **Сертификаты** продлеваются автоматически (certbot 12 ч + nginx reload 6 ч).

## Ключевые env-переменные Keycloak (26.x)

Заданы в [`keycloak/docker-compose.yml`](../keycloak/docker-compose.yml):

- `KC_DB` / `KC_DB_URL` — СУБД и JDBC-строка (`postgres`)
- `KC_DB_USERNAME` / `KC_DB_PASSWORD` — доступ к БД
- `KC_HOSTNAME` — публичный URL (`https://домен`), для ссылок/редиректов
- `KC_HTTP_ENABLED=true` — разрешить http внутрь (TLS снят на nginx)
- `KC_PROXY_HEADERS=xforwarded` — доверять `X-Forwarded-*` от nginx
- `KC_HEALTH_ENABLED=true` — включить эндпоинты `/health`
- `KC_BOOTSTRAP_ADMIN_USERNAME` / `KC_BOOTSTRAP_ADMIN_PASSWORD` — первый админ (только при первом старте)

## Источники

- [Keycloak 26.5.0 released](https://www.keycloak.org/2026/01/keycloak-2650-released)
- [Keycloak — server container guide](https://github.com/keycloak/keycloak/blob/26.5.2/docs/guides/server/containers.adoc)
- [Keycloak — reverse proxy guide](https://github.com/keycloak/keycloak/blob/26.5.2/docs/guides/server/reverseproxy.adoc)
- [Claude — Set up single sign-on (SSO)](https://support.claude.com/en/articles/13132885-set-up-single-sign-on-sso)

# Базовая настройка Debian-сервера под Docker

Общая для обоих серверов часть: обновление системы, Docker, файрвол, выделенный
пользователь и принцип работы TLS-сертификатов. И Keycloak (`02-keycloak.md`), и стек
мониторинга (`03-telemetry.md`) ставятся на **отдельный** чистый сервер, но базу проходят
одинаково — поэтому она вынесена сюда. Выполняется на каждом сервере.

Предполагается **чистый Debian 12** с доступом по SSH (root или пользователь с sudo) и
публичным IP.

---

## Шаг 0. DNS-записи (делать первым делом)

DNS разъезжается не мгновенно, а без рабочей записи certbot не выпустит сертификат —
поэтому A-записи добавляют **до** запуска стека, пока настраивается сервер.

Какие именно записи нужны — зависит от сервера:

| Сервер           | Записи (тип A → IP сервера)                |
| ---------------- | ------------------------------------------ |
| Keycloak         | `auth`                                     |
| Мониторинг       | `grafana`, `otel`                          |

Проверка, что запись разошлась (обычно 1–10 мин):

```bash
dig +short auth.example.com
# должен вернуть IP вашего сервера
```

---

## Шаг 1. Обновить систему

```bash
ssh root@IP_СЕРВЕРА
apt update && apt upgrade -y
```

---

## Шаг 2. Установить Docker

Ставим из официального репозитория docker.com — пакет из репозитория Debian отстаёт по
версии.

```bash
apt install -y ca-certificates curl gnupg

install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg \
  | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
  https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
  | tee /etc/apt/sources.list.d/docker.list > /dev/null

apt update
apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable --now docker
```

Проверка:

```bash
docker --version
docker compose version
```

> Быстрая альтернатива одной командой — `curl -fsSL https://get.docker.com | sh`. Удобно,
> но ставит из скрипта без контроля версий; для продакшена предпочтителен способ выше.

---

## Шаг 3. Файрвол (ufw)

Снаружи открываем только SSH и 80/443. Внутренние порты стеков (Keycloak 8080, Postgres
5432, коллектор 4318, Prometheus 9090, Loki 3100, Grafana 3000) наружу не торчат — доступ
к ним только внутри docker-сети, а HTTP/HTTPS-трафик заходит через nginx.

```bash
apt install -y ufw

ufw default deny incoming
ufw default allow outgoing
ufw allow OpenSSH
ufw allow 80/tcp
ufw allow 443/tcp
ufw enable

ufw status
```

> **Важный нюанс.** Docker публикует порты в обход ufw (правит iptables напрямую). Поэтому
> опубликованные через `ports:` порты (80/443 у nginx) будут доступны снаружи независимо
> от ufw — это ожидаемо. Безопасность здесь держится на том, что **внутренние сервисы
> портов наружу не публикуют** (нет строки `ports:` — нет доступа снаружи), а не на ufw.
> Не добавляйте `ports:` к Postgres/Keycloak/Prometheus/Loki/Grafana.

---

## Шаг 4. Выделенный пользователь для Docker

Запускать compose от root — плохая практика. На каждом сервере заводим отдельного
системного пользователя, добавляем в группу `docker` и отдаём ему каталог проекта в
`/opt`. Имя пользователя и каталога — по сервису (`keycloak` или `monitoring`):

```bash
# пример для сервиса monitoring; для Keycloak подставьте keycloak
SERVICE=monitoring

useradd -r -m -s /bin/bash "$SERVICE"
usermod -aG docker "$SERVICE"
mkdir -p "/opt/$SERVICE"
chown -R "$SERVICE:$SERVICE" "/opt/$SERVICE"
```

Дальше всё в `/opt/$SERVICE` делаем от имени этого пользователя:

```bash
sudo -u monitoring -i      # открывает shell от имени monitoring
cd /opt/monitoring
docker info                # проверка, что docker доступен без sudo
```

Конкретные каталоги:
- Keycloak → `/opt/keycloak`, пользователь `keycloak`
- Мониторинг → `/opt/monitoring`, пользователь `monitoring`

---

## Шаг 5. Как сюда попадают файлы конфигурации

Все конфиги уже лежат в этом репозитории — создавать их руками не нужно. На сервер
копируется соответствующий каталог (`keycloak/` или `monitoring/`) целиком, например:

```bash
# с локальной машины, имея репозиторий
scp -r monitoring/ root@IP_СЕРВЕРА:/opt/monitoring
# затем на сервере отдать каталог пользователю сервиса:
chown -R monitoring:monitoring /opt/monitoring
```

Либо склонировать репозиторий на сервер и скопировать нужный подкаталог. После этого
остаётся скопировать `.env.example` → `.env`, заполнить секреты и запустить
`init-letsencrypt.sh` (см. доки конкретного сервиса).

---

## Шаг 6. Как работает TLS (certbot + `init-letsencrypt.sh`)

Оба стека получают бесплатный сертификат Let's Encrypt по проверке **HTTP-01**:
Let's Encrypt стучится на `http://домен/.well-known/acme-challenge/...`, certbot заранее
кладёт туда файл-доказательство владения доменом (пишет в `/var/www/certbot`, nginx
отдаёт эти файлы по :80).

**Проблема «курицы и яйца»:** nginx с `:443`-блоком не стартует без файла сертификата, а
сертификат нельзя получить без работающего nginx. Решение — скрипт `init-letsencrypt.sh`:
кладёт временный самоподписанный сертификат (чтобы nginx поднялся), поднимает стек,
затем заменяет временный сертификат настоящим и перезагружает nginx. Это **разовая**
операция при установке.

**Продление автоматическое:** контейнер `certbot` крутит `certbot renew` каждые 12 ч,
nginx раз в 6 ч делает `reload` и подхватывает обновлённый сертификат. Руками ничего
делать не нужно.

Проверить механизм продления (ничего не меняет, только симулирует):

```bash
docker compose run --rm certbot renew --dry-run
# "Congratulations, all simulated renewals succeeded" — настроено верно
```

---

Дальше — по конкретному серверу:
- **Keycloak** → [`02-keycloak.md`](02-keycloak.md)
- **Мониторинг (OTel + Prometheus + Loki + Grafana)** → [`03-telemetry.md`](03-telemetry.md)

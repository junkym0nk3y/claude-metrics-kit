#!/bin/sh
# Разовый выпуск первого сертификата. Запускать ПОСЛЕ того, как заданы
# переменные из .env:  set -a; . ./.env; set +a
set -e

COMPOSE="docker compose"

if [ -z "$KC_DOMAIN" ] || [ -z "$ACME_EMAIL" ]; then
    echo "Задайте KC_DOMAIN и ACME_EMAIL (set -a; . ./.env; set +a)"
    exit 1
fi

rsa_key_size=4096
cert_path="/etc/letsencrypt/live/$KC_DOMAIN"

echo "### Временный самоподписанный сертификат для $KC_DOMAIN ..."
$COMPOSE run --rm --entrypoint "\
  sh -c 'mkdir -p $cert_path && \
  openssl req -x509 -nodes -newkey rsa:$rsa_key_size -days 1 \
    -keyout $cert_path/privkey.pem \
    -out $cert_path/fullchain.pem \
    -subj /CN=localhost'" certbot

echo "### Поднимаем стек (nginx стартует с временным сертификатом) ..."
$COMPOSE up -d

echo "### Удаляем временный сертификат ..."
$COMPOSE run --rm --entrypoint "\
  rm -rf /etc/letsencrypt/live/$KC_DOMAIN \
    /etc/letsencrypt/archive/$KC_DOMAIN \
    /etc/letsencrypt/renewal/$KC_DOMAIN.conf" certbot

echo "### Запрашиваем настоящий сертификат Let's Encrypt ..."
$COMPOSE run --rm --entrypoint "\
  certbot certonly --webroot -w /var/www/certbot \
    --email $ACME_EMAIL \
    -d $KC_DOMAIN \
    --rsa-key-size $rsa_key_size \
    --agree-tos \
    --no-eff-email \
    --force-renewal" certbot

echo "### Перезагружаем nginx ..."
$COMPOSE exec nginx nginx -s reload

echo "### Готово: https://$KC_DOMAIN"

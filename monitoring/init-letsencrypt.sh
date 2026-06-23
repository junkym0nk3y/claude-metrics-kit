#!/bin/sh
# Разовый скрипт для первого выпуска сертификата.
# certbot запрашивает один сертификат сразу на оба домена (SAN: GRAFANA_DOMAIN + OTEL_DOMAIN).
# Запускать из /opt/monitoring после: set -a; . ./.env; set +a
set -e

COMPOSE="docker compose"

if [ -z "$GRAFANA_DOMAIN" ] || [ -z "$OTEL_DOMAIN" ] || [ -z "$ACME_EMAIL" ]; then
    echo "Задайте GRAFANA_DOMAIN, OTEL_DOMAIN и ACME_EMAIL в .env"
    exit 1
fi

cert_path="/etc/letsencrypt/live/$GRAFANA_DOMAIN"

echo "### Временный самоподписанный сертификат для $GRAFANA_DOMAIN ..."
$COMPOSE run --rm --entrypoint "\
  sh -c 'mkdir -p $cert_path && \
  openssl req -x509 -nodes -newkey rsa:4096 -days 1 \
    -keyout $cert_path/privkey.pem \
    -out $cert_path/fullchain.pem \
    -subj /CN=localhost'" certbot

echo "### Поднимаем стек (nginx стартует с временным сертификатом) ..."
$COMPOSE up -d

echo "### Удаляем временный сертификат ..."
$COMPOSE run --rm --entrypoint "\
  rm -rf /etc/letsencrypt/live/$GRAFANA_DOMAIN \
    /etc/letsencrypt/archive/$GRAFANA_DOMAIN \
    /etc/letsencrypt/renewal/$GRAFANA_DOMAIN.conf" certbot

echo "### Запрашиваем настоящий сертификат (SAN: оба домена) ..."
$COMPOSE run --rm --entrypoint "\
  certbot certonly --webroot -w /var/www/certbot \
    --email $ACME_EMAIL \
    -d $GRAFANA_DOMAIN \
    -d $OTEL_DOMAIN \
    --rsa-key-size 4096 \
    --agree-tos \
    --no-eff-email \
    --force-renewal" certbot

echo "### Перезагружаем nginx ..."
$COMPOSE exec nginx nginx -s reload

echo ""
echo "### Готово:"
echo "  Grafana: https://$GRAFANA_DOMAIN"
echo "  OTLP:    https://$OTEL_DOMAIN/v1/metrics"

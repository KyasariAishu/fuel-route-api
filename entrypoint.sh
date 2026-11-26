#!/bin/sh
set -e

SEED_MARKER="$(dirname "$DB_PATH")/.seeded"

echo "Applying migrations..."
python manage.py migrate --noinput

if [ -f "$SEED_MARKER" ]; then
    echo "Seed already completed, skipping."
else
    echo "Seeding stations..."
    python manage.py load_fuel_prices data/fuel-prices-for-be-assessment.csv > /dev/null
    python manage.py geocode_stations
    touch "$SEED_MARKER"
    echo "Seed completed."
fi

echo "Starting app..."
exec "$@"

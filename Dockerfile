FROM python:3.13-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1\
    DB_PATH=/data/db.sqlite3

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .

# new: create the data folder and make the script executable
RUN mkdir -p /data && chmod +x /app/entrypoint.sh

EXPOSE 8000

# new: entrypoint runs first, then CMD is passed to it
ENTRYPOINT ["/app/entrypoint.sh"]
CMD ["gunicorn", "fuelroute.wsgi:application", "--bind", "0.0.0.0:8000", "--workers", "2", "--threads", "4", "--timeout", "120", "--access-logfile", "-", "--error-logfile", "-"]

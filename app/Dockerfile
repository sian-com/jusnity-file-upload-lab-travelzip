FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .

# 脆弱性：アプリを root のまま動かす（L3 権限層）。全サイト分のバックアップを
# だれでも読めるモード（644）でアプリ内に同梱・残存させている（L4 データ保持層）。
RUN chmod -R 644 /app/data/backups/*.dump || true

EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]

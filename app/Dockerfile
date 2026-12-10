FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# 非 root の実行ユーザー（L3）。
RUN groupadd -r -g 10001 appuser && useradd -r -g appuser -u 10001 -s /sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .
# コード（/app）は root の持ち物のままにし、実行ユーザーからは書き換えられないようにする。
# 実行時は docker-compose.yml でルートを読み取り専用にし、書けるのはアップロード先と /tmp（どちらも noexec）だけ（L2）。
RUN mkdir -p /var/lab-uploads && chown appuser:appuser /var/lab-uploads && chmod 0750 /var/lab-uploads

USER appuser
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]

FROM python:3.12-slim

WORKDIR /ingest

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY ingest.py .
COPY ../scripts/config.py .
COPY ../data/ data/

CMD ["python", "ingest/ingest.py"]

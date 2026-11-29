FROM python:3.12-slim
RUN pip install --no-cache-dir requests psycopg2-binary
WORKDIR /work
COPY ingest/ ingest/
COPY data/ data/
CMD ["python", "ingest/ingest.py"]
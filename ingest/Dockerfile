FROM python:3.12-slim
COPY ingest/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
WORKDIR /work
COPY ingest/ ingest/
COPY data/ data/
CMD ["python", "ingest/ingest.py"]
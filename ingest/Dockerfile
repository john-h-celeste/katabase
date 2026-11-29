# install python packages and run app

FROM python:3.12.8-slim-bookworm

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR /ingest

COPY ingest/requirements.txt .
RUN pip install -r requirements.txt

COPY ingest/ingest.py .
COPY scripts/config.py .
COPY data/ data/

CMD ["python", "ingest.py"]

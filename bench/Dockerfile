FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir \
    pandas \
    scikit-learn \
    psycopg2-binary \
    sqlalchemy

COPY run_bench.py . 

CMD ["python"]
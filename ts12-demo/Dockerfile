# The TS12 demo: the fake bank + fake merchant web frontends.
# A single small Flask app that drives the deployed siros-issuer (bank)
# and siros-verifier-ts12 (merchant) APIs and presents the realistic
# issuance / payment user flow. See app.py.
FROM python:3.13-slim

WORKDIR /app
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py ./
COPY templates ./templates

ENV PORT=8080
EXPOSE 8080
CMD ["gunicorn", "-b", "0.0.0.0:8080", "-w", "2", "app:app"]

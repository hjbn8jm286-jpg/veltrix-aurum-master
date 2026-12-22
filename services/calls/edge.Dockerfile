FROM python:3.13-slim
WORKDIR /srv
COPY requirements.txt .
RUN pip install --disable-pip-version-check --no-cache-dir -r requirements.txt
COPY server.py .
USER 65437:65437
ENV PYTHONDONTWRITEBYTECODE=1
ENTRYPOINT ["python","-u","server.py","/run/secrets/edge.json","--edge","--bind","0.0.0.0"]

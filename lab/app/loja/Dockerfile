# Imagem do serviço loja. Um Dockerfile por serviço: cada um sobe, versiona e
# escala por conta própria, que é o motivo de existirem dois serviços aqui.
FROM python:3.12-slim

# Usuário sem privilégio: nada aqui precisa de root.
RUN useradd --create-home --uid 10001 app

WORKDIR /app

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# --chown e chmod existem por um motivo concreto: o COPY preserva a permissão
# do arquivo de origem. Se o repositório foi clonado com umask restritivo, o
# código chega como 600 e o usuário sem privilégio não consegue LER o próprio
# código. O sintoma é gunicorn com PermissionError em wsgi.py.
COPY --chown=app:app wsgi.py .
COPY --chown=app:app loja ./loja
RUN chmod -R a+rX /app

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8080

# ===== Configuracao OpenTelemetry via variaveis de ambiente =====
# Tudo o que e propriedade DESTA imagem fica aqui, e nao em manifesto: o nome
# do servico, o protocolo e quais sinais exportar nao mudam de ambiente para
# ambiente. Continuam sobrescreviveis pelo Deployment, se um dia precisar.
#
# O que NAO esta aqui, e por que:
#   OTEL_EXPORTER_OTLP_ENDPOINT   vem do Secret: muda com a regiao da conta
#   OTEL_EXPORTER_OTLP_HEADERS    vem do Secret: e a credencial
#   OTEL_RESOURCE_ATTRIBUTES      vem do Deployment: carrega o nome do pod
ENV OTEL_SERVICE_NAME="loja" \
    SERVICE_VERSION="1.0.0" \
    OTEL_EXPORTER_OTLP_PROTOCOL="http/protobuf" \
    OTEL_TRACES_EXPORTER="otlp" \
    OTEL_METRICS_EXPORTER="otlp" \
    OTEL_LOGS_EXPORTER="otlp" \
    OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE="delta" \
    OTEL_METRIC_EXPORT_INTERVAL="10000" \
    OTEL_TRACES_SAMPLER="always_on" \
    OTEL_PYTHON_LOG_CORRELATION="true" \
    OTEL_PYTHON_LOGGING_AUTO_INSTRUMENTATION_ENABLED="true"

USER app
EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=20s --retries=3 \
  CMD curl -sf http://localhost:${PORT}/health || exit 1

# opentelemetry-instrument lê as variáveis OTEL_* e instrumenta Flask e
# requests antes de a aplicação subir. Nenhuma linha de código para isso.
# UM worker e muitas threads, e o motivo é concreto.
#
# O estado dos cenários vive EM MEMÓRIA. Com 2 workers são dois processos, cada
# um com a sua cópia: o POST /_cenario altera um, e o outro continua como
# estava. No teste, com 100% de erro configurado, só 2 de 6 requisições
# falhavam. Um processo resolve.
#
# Capacidade não sofre porque esta aplicação passa o tempo ESPERANDO (sleep,
# HTTP, banco simulado), e para esperar o recurso certo é thread.
#   1 worker x 32 threads = 32 requisições simultâneas
# A conta: simultâneas = req/s x latência média. A 10 req/s com 600ms, 6 bastam.
CMD ["sh", "-c", "exec opentelemetry-instrument gunicorn \
  --bind 0.0.0.0:${PORT} --workers 1 --threads 32 --timeout 60 \
  --access-logfile - wsgi:app"]

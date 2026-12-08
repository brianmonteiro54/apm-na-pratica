# Imagem do serviço catalogo. Um Dockerfile por serviço: cada um sobe, versiona e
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
COPY --chown=app:app catalogo ./catalogo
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
ENV OTEL_SERVICE_NAME="catalogo" \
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
# Capacidade: esta aplicação passa o tempo ESPERANDO (sleep, HTTP, banco
# simulado), então quem dá capacidade é thread, não worker.
#   2 workers x 16 threads = 32 requisições simultâneas por pod
# O catálogo NÃO guarda estado, então aqui dois workers são seguros.
# A conta que importa: simultâneas = req/s x latência média. A 10 req/s com
# 600ms de média, 6 bastam. Com 8 slots, 12 req/s já formava fila e a latência
# subia sem parar, o que estraga o histograma da aula.
CMD ["sh", "-c", "exec opentelemetry-instrument gunicorn \
  --bind 0.0.0.0:${PORT} --workers 2 --threads 16 --timeout 60 \
  --access-logfile - wsgi:app"]

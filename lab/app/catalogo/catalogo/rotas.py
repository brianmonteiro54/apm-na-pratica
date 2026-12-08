"""Rotas do catálogo: o serviço do outro lado da chamada.

Existe por dois motivos, os dois pedagógicos:

  1. o mapa de serviços só tem aresta se existirem dois serviços
  2. a propagação de contexto só é visível quando o span filho nasce em OUTRO
     processo, carregando o mesmo trace_id

Cada rota tem um span de banco com duração fixa, para o desenho da cascata ser
o mesmo em toda aula.
"""

import os
import random
import time

from flask import Blueprint, jsonify

from opentelemetry import trace
from opentelemetry.trace import SpanKind

VERSAO = os.getenv("SERVICE_VERSION", "1.0.0")

bp = Blueprint("catalogo", __name__)
tracer = trace.get_tracer("catalogo")


def consulta(nome, segundos, sql):
    with tracer.start_as_current_span(nome, kind=SpanKind.CLIENT) as span:
        span.set_attribute("db.system", "postgresql")
        span.set_attribute("db.name", "catalogo")
        span.set_attribute("db.statement", sql)
        time.sleep(segundos)


@bp.get("/itens")
def itens():
    consulta("SELECT itens", 0.170, "SELECT * FROM itens WHERE ativo = true")
    return jsonify(itens=[f"produto-{i}" for i in range(12)], versao=VERSAO)


@bp.get("/estoque")
def estoque():
    consulta("SELECT estoque", 0.200, "SELECT saldo FROM estoque WHERE sku = %s")
    return jsonify(saldo=random.randint(1, 90))


@bp.get("/frete")
def frete():
    consulta("SELECT frete", 0.180, "SELECT valor FROM fretes WHERE cep = %s")
    return jsonify(valor=round(random.uniform(9, 45), 2))


@bp.get("/health")
def health():
    return jsonify(ok=True, versao=VERSAO)

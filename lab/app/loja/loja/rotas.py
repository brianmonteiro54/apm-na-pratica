"""As rotas da loja, uma por cenário dos slides.

  GET  /                  a interface
  POST /finalizar         slide 08 · a cascata, com o buraco sem span
  GET  /carrinho          slide 10 · o N mais 1 (?corrigido=1 para a cura)
  GET  /produtos          slide 09 · em sequência (?paralelo=1 para a cura)
  GET  /relatorio         slide 18 · serialização pesada, span sem filho
  POST /_cenario          slide 16 · liga lentidão e erro no pagamento
  GET  /_estado           o que está ligado agora
  GET  /health            sonda de saúde
"""

import json
import os
import random
from concurrent.futures import ThreadPoolExecutor

import requests
from flask import Blueprint, Response, jsonify, render_template, request

from opentelemetry import context as otel_context
from opentelemetry import trace
from opentelemetry.trace import SpanKind, Status, StatusCode

from . import cenarios
from .spans import atributo_no_span_atual, dormir, span_de_banco, tracer

CATALOGO = os.getenv("CATALOGO_URL", "http://catalogo:8080")
VERSAO = os.getenv("SERVICE_VERSION", "1.0.0")

bp = Blueprint("loja", __name__)


@bp.get("/")
def home():
    return render_template("index.html", versao=VERSAO)


@bp.get("/health")
def health():
    return jsonify(ok=True, versao=VERSAO)


# ---------------------------------------------------------------------------
# slide 08 · a cascata de spans, com o buraco de propósito
# ---------------------------------------------------------------------------
@bp.post("/finalizar")
def finalizar():
    corpo = request.get_json(silent=True) or {}
    pedido = corpo.get("id") or f"ped-{random.randint(1000, 9999)}"

    atributo_no_span_atual("pedido.id", pedido)
    atributo_no_span_atual("loja.versao", VERSAO)

    with tracer.start_as_current_span("validar_pedido"):
        dormir(0.022)

    # A chamada ao catálogo: o span de cliente vem da instrumentação automática
    # do requests, e o span de servidor nasce do outro lado com o mesmo trace_id.
    itens = requests.get(f"{CATALOGO}/itens", timeout=10).json()

    with tracer.start_as_current_span("pagamento", kind=SpanKind.CLIENT) as span:
        span.set_attribute("peer.service", "gateway-pagamento")
        span.set_attribute("pagamento.valor", round(random.uniform(50, 900), 2))
        espera = cenarios.latencia_do_pagamento()
        span.set_attribute("pagamento.espera_ms", round(espera * 1000))
        dormir(espera)

        if cenarios.sorteio("pagamento_erro_pct"):
            span.set_status(Status(StatusCode.ERROR, "gateway recusou"))
            span.record_exception(RuntimeError("gateway de pagamento devolveu 502"))
            trace.get_current_span().set_status(
                Status(StatusCode.ERROR, "pagamento recusado"))
            return jsonify(erro="pagamento recusado", pedido=pedido), 502

    # -----------------------------------------------------------------------
    # O BURACO DO SLIDE 08, de propósito e documentado.
    #
    # Meio segundo de trabalho fora de qualquer span. No trace isso aparece
    # como tempo que ninguém explica, e é o defeito mais comum em produção.
    #
    # Acontece em parte das requisições por dois motivos: é assim na vida real,
    # onde um caminho do código faz mais trabalho que o outro, e deixa o
    # histograma com DOIS MONTES. Monte duplo é a assinatura de dois caminhos,
    # e é um achado que vale comentar na aula.
    # -----------------------------------------------------------------------
    if cenarios.sorteio("buraco_pct"):
        atributo_no_span_atual("loja.caminho", "com-recalculo")
        dormir(0.49)
    else:
        atributo_no_span_atual("loja.caminho", "direto")

    span_de_banco("INSERT pedido", 0.052,
                  "INSERT INTO pedidos (id, total) VALUES (%s, %s)")

    return jsonify(pedido=pedido, itens=len(itens.get("itens", [])), status="ok")


# ---------------------------------------------------------------------------
# slide 10 · o N mais 1
# ---------------------------------------------------------------------------
@bp.get("/carrinho")
def carrinho():
    corrigido = request.args.get("corrigido") == "1"
    atributo_no_span_atual("carrinho.corrigido", corrigido)

    span_de_banco("SELECT carrinho", 0.031,
                  "SELECT * FROM carrinhos WHERE id = %s")

    total = cenarios.atual()["n1_itens"]
    if corrigido:
        span_de_banco(
            "SELECT carrinho com JOIN", 0.060,
            "SELECT * FROM carrinhos c JOIN itens i ON i.carrinho_id = c.id",
        )
    else:
        for i in range(total):
            # Consulta parametrizada, e o id num atributo proprio: no APM isso
            # vira UMA consulta chamada 50 vezes, nao 50 consultas diferentes.
            span_de_banco("SELECT item", 0.028,
                          "SELECT * FROM itens WHERE id = %s",
                          **{"db.item_id": i})

    atributo_no_span_atual("carrinho.itens", total)
    return jsonify(itens=total, corrigido=corrigido)


# ---------------------------------------------------------------------------
# slide 09 · em sequência ou ao mesmo tempo
# ---------------------------------------------------------------------------
@bp.get("/produtos")
def produtos():
    paralelo = request.args.get("paralelo") == "1"
    atributo_no_span_atual("produtos.paralelo", paralelo)
    rotas = ["/itens", "/estoque", "/frete"]

    def buscar(rota):
        return requests.get(f"{CATALOGO}{rota}", timeout=10).status_code

    if paralelo:
        # O contexto do OpenTelemetry é POR THREAD. Sem anexá-lo na thread
        # nova, as três chamadas nascem sem pai e o trace aparece quebrado.
        # A aplicação funciona e só a telemetria sai errada, que é o pior
        # tipo de defeito: silencioso.
        pai = otel_context.get_current()

        def buscar_no_contexto(rota):
            token = otel_context.attach(pai)
            try:
                return buscar(rota)
            finally:
                otel_context.detach(token)

        with ThreadPoolExecutor(max_workers=len(rotas)) as pool:
            list(pool.map(buscar_no_contexto, rotas))
    else:
        for rota in rotas:
            buscar(rota)

    return jsonify(chamadas=len(rotas), paralelo=paralelo)


# ---------------------------------------------------------------------------
# slide 18 · trabalho de CPU dentro de um span sem filho
# ---------------------------------------------------------------------------
@bp.get("/relatorio")
def relatorio():
    linhas = max(100, min(60000, int(request.args.get("linhas", 9000))))

    with tracer.start_as_current_span("montar_resposta") as span:
        span.set_attribute("relatorio.linhas", linhas)

        with tracer.start_as_current_span("validar"):
            dormir(0.03)

        # Serialização repetida: span largo, raso e sem filho nenhum.
        # No flame graph, json.dumps domina a largura.
        dados = [
            {"id": i, "nome": f"produto-{i}", "tags": [f"t{j}" for j in range(12)]}
            for i in range(linhas)
        ]
        texto = ""
        for _ in range(22):
            texto = json.dumps(dados)

        span.set_attribute("relatorio.bytes", len(texto))

    return Response(texto[:400] + "...", mimetype="application/json")


# ---------------------------------------------------------------------------
# slide 16 · ligar e desligar a dependência problemática
# ---------------------------------------------------------------------------
@bp.post("/_cenario")
def mudar_cenario():
    corpo = request.get_json(silent=True) or {}
    if corpo.get("restaurar"):
        return jsonify(cenario=cenarios.restaurar(), aplicados={"restaurar": True})
    estado, aplicados = cenarios.ajustar(corpo)
    return jsonify(cenario=estado, aplicados=aplicados)


@bp.get("/_estado")
def estado():
    # O pod aparece na resposta porque o estado dos cenários é por processo:
    # se algum dia houver mais de uma réplica, isto denuncia na hora.
    return jsonify(cenario=cenarios.atual(), versao=VERSAO, catalogo=CATALOGO,
                   pod=os.getenv("POD_NAME", "local"))

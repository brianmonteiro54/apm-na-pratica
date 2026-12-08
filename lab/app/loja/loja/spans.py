"""Ajudantes de instrumentação.

Duas funções, e as duas existem por motivo didático:

  dormir()         dá nome ao trabalho simulado. Sem isso o flame graph
                   mostraria só time.sleep e ninguém aprenderia nada
  span_de_banco()  cria o span de consulta com os atributos da convenção
                   semântica, que é o que faz o APM reconhecer "banco de dados"
                   em vez de "uma função qualquer"
"""

import time

from opentelemetry import trace
from opentelemetry.trace import SpanKind

tracer = trace.get_tracer("loja")


def dormir(segundos):
    """Trabalho simulado, com nome próprio na pilha de chamadas."""
    time.sleep(max(0.0, segundos))


def span_de_banco(nome, segundos, consulta, banco="loja", **atributos):
    """Um span de consulta ao banco, com os atributos que o APM espera.

    db.system e db.statement não são enfeite: são o que faz a ferramenta
    classificar o span como banco de dados, agrupar por consulta e calcular
    tempo gasto em banco por endpoint.
    """
    # O db.statement tem de ser a consulta PARAMETRIZADA, com %s no lugar do
    # valor. Interpolar o valor ali cria uma consulta nova a cada chamada: no
    # painel de bancos do APM, o N mais 1 apareceria como 50 consultas
    # diferentes em vez de UMA chamada 50 vezes, que e a assinatura real do
    # problema. O valor, quando interessa, vai num atributo proprio.
    with tracer.start_as_current_span(nome, kind=SpanKind.CLIENT) as span:
        span.set_attribute("db.system", "postgresql")
        span.set_attribute("db.name", banco)
        span.set_attribute("db.statement", consulta)
        for chave, valor in atributos.items():
            span.set_attribute(chave, valor)
        dormir(segundos)
        return span


def atributo_no_span_atual(chave, valor):
    trace.get_current_span().set_attribute(chave, valor)

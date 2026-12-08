"""Estado dos cenários e a distribuição de latência.

Separado das rotas de propósito: é aqui que mora a decisão mais importante do
laboratório, e ela merece um arquivo só para ela.

A cauda do p99 nasce DESTE arquivo, não do gerador de carga. É isso que faz o
exemplar do p99 abrir um trace que EXPLICA a lentidão, em vez de um trace
qualquer que só confirma que ela existe.
"""

import random
import threading

# ---------------------------------------------------------------------------
# Os parâmetros mudam em tempo de execução, pelo POST /_cenario, para você
# ligar a dependência lenta no meio da aula sem reiniciar nada.
# ---------------------------------------------------------------------------
PADRAO = {
    "pagamento_lento_ms": 0,   # atraso fixo somado ao span do pagamento
    "pagamento_erro_pct": 0,   # porcentagem de pagamentos que falham
    "n1_itens": 50,            # quantas consultas o N mais 1 dispara
    "cauda_pct": 5,            # porcentagem que cai na distribuição lenta
    "buraco_pct": 20,          # porcentagem que passa pelo trecho sem instrumentação
}

_trava = threading.Lock()
_estado = dict(PADRAO)


def atual():
    with _trava:
        return dict(_estado)


def ajustar(novos):
    """Aplica só as chaves conhecidas, preservando o tipo de cada uma."""
    aplicados = {}
    with _trava:
        for chave, valor in (novos or {}).items():
            if chave in _estado:
                _estado[chave] = type(PADRAO[chave])(valor)
                aplicados[chave] = _estado[chave]
        return dict(_estado), aplicados


def restaurar():
    with _trava:
        _estado.update(PADRAO)
        return dict(_estado)


def sorteio(chave):
    """True se a requisição atual deve cair naquele caminho."""
    return random.random() * 100 < atual()[chave]


def latencia_do_pagamento():
    """Distribuição assimétrica: rápida quase sempre, lenta de vez em quando.

    Duas lognormais, e a escolha entre elas é o que cria a cauda:

      caminho normal   mediana perto de 120ms
      caminho lento    mediana perto de 2,5s, com teto de 8s

    Em cima disso entra o atraso fixo do cenário, que é o que você liga na
    demonstração do slide 16.
    """
    estado = atual()
    if random.random() * 100 < estado["cauda_pct"]:
        base = random.lognormvariate(0.9, 0.45)
    else:
        base = random.lognormvariate(-2.1, 0.35)
    return min(base, 8.0) + estado["pagamento_lento_ms"] / 1000.0

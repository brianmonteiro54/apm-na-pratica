#!/usr/bin/env bash
# =============================================================================
# Gerador de carga · dispara requisições e mede do lado de quem chama
# =============================================================================
#   ./carga.sh                          10 req/s por 10 minutos, mistura da aula
#   ./carga.sh --url http://... --rps 20 --minutos 30
#   ./carga.sh --mistura n1             só a rota do N mais 1
#   ./carga.sh --rps 40 --minutos 2     rajada curta, para o p99 aparecer rápido
#
# O que este script faz e o que ele NÃO faz
# -----------------------------------------
# Controla só a vazão, a duração e a mistura de rotas. A distribuição de
# latência, com p50 baixo e cauda longa, nasce do comportamento da LOJA. É isso
# que faz o exemplar do p99 abrir um trace que EXPLICA a lentidão.
#
# A cada 15 segundos ele imprime p50, p95 e p99 medidos aqui. Compare com o
# painel do APM: os números devem bater. Quando não batem, a diferença é rede,
# e isso também é aula.
# =============================================================================
set -uo pipefail

URL="${URL:-http://localhost:8080}"
RPS="${RPS:-8}"
MINUTOS="${MINUTOS:-10}"
MISTURA="${MISTURA:-aula}"

while [ $# -gt 0 ]; do
  case "$1" in
    --url)     URL="$2"; shift 2 ;;
    --rps)     RPS="$2"; shift 2 ;;
    --minutos) MINUTOS="$2"; shift 2 ;;
    --mistura) MISTURA="$2"; shift 2 ;;
    -h|--help) sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "argumento desconhecido: $1" >&2; exit 1 ;;
  esac
done

URL="${URL%/}"

# -----------------------------------------------------------------------------
# As misturas. Cada linha é "peso metodo rota".
# A da aula é pensada para alimentar todos os painéis ao mesmo tempo:
#   finalizar enche o histograma e produz a cauda do p99
#   produtos  alimenta o mapa de serviços com três arestas
#   carrinho  deixa alguns pentes de N mais 1 para procurar
#   relatorio dá trabalho de CPU para o profiling ter o que ver
# -----------------------------------------------------------------------------
case "$MISTURA" in
  aula)      PESOS=("70 POST /finalizar" "15 GET /produtos" "10 GET /carrinho" "5 GET /relatorio") ;;
  finalizar) PESOS=("100 POST /finalizar") ;;
  n1)        PESOS=("100 GET /carrinho") ;;
  produtos)  PESOS=("100 GET /produtos") ;;
  relatorio) PESOS=("100 GET /relatorio") ;;
  *) echo "mistura inválida: $MISTURA (use aula, finalizar, n1, produtos ou relatorio)" >&2; exit 1 ;;
esac

command -v curl >/dev/null || { echo "curl não encontrado" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; exit 0' INT TERM EXIT

# -----------------------------------------------------------------------------
# Uma requisição. Grava "milissegundos codigo" numa linha do arquivo de
# resultados. Cada chamada roda em segundo plano, então a vazão real é a
# pedida, e não a que o tempo de resposta permitiria.
# -----------------------------------------------------------------------------
disparar() {
  local metodo="$1" rota="$2" extra=()
  [ "$metodo" = "POST" ] && extra=(-d '{}' -H 'content-type: application/json')
  local saida
  saida="$(curl -s -o /dev/null -X "$metodo" "${extra[@]}" \
            -w '%{time_total} %{http_code}' --max-time 30 "$URL$rota" 2>/dev/null)" || saida="30 000"
  local segundos codigo
  segundos="${saida% *}"; codigo="${saida##* }"
  awk -v s="$segundos" -v c="$codigo" 'BEGIN{printf "%d %s\n", s*1000, c}' >> "$TMP/r"
}

sortear() {
  local total=0 peso
  for linha in "${PESOS[@]}"; do total=$((total + ${linha%% *})); done
  local n=$((RANDOM % total)) acumulado=0
  for linha in "${PESOS[@]}"; do
    peso="${linha%% *}"
    acumulado=$((acumulado + peso))
    if [ "$n" -lt "$acumulado" ]; then
      echo "${linha#* }"
      return
    fi
  done
  echo "${PESOS[-1]#* }"
}

percentis() {
  local arquivo="$1"
  [ -s "$arquivo" ] || { echo "sem amostras ainda"; return; }
  awk '{print $1}' "$arquivo" | sort -n > "$TMP/ord"
  awk -v erros="$(awk '$2 !~ /^2/' "$arquivo" | wc -l)" '
    { t[NR] = $1 }
    END {
      if (NR == 0) { print "sem amostras"; exit }
      p50 = t[int(NR * 0.50) + (NR > 1)]
      p95 = t[int(NR * 0.95) + (NR > 1)]
      p99 = t[int(NR * 0.99) + (NR > 1)]
      printf "%d requisições · %d erro(s) · p50 %dms · p95 %dms · p99 %dms · máximo %dms\n",
             NR, erros, p50, p95, p99, t[NR]
    }' "$TMP/ord"
}

# -----------------------------------------------------------------------------
INTERVALO="$(awk -v r="$RPS" 'BEGIN{printf "%.4f", (r > 0 ? 1/r : 0.2)}')"
FIM=$(( $(date +%s) + $(awk -v m="$MINUTOS" 'BEGIN{printf "%d", m*60}') ))

printf '\033[1;35m▸ carga em %s\033[0m\n' "$URL"
printf '  %s req/s · %s min · mistura "%s"\n' "$RPS" "$MINUTOS" "$MISTURA"

if ! curl -sf --max-time 10 "$URL/health" >/dev/null 2>&1; then
  printf '\033[0;31m  ✗ %s/health não respondeu. A loja está no ar?\033[0m\n' "$URL" >&2
  exit 1
fi

# Mede a linha de base da rede com a rota mais leve que existe. Medindo de um
# notebook contra us-east-1, isso passa de 300ms, e sem descontar essa parcela
# toda requisição "rápida" parece lenta. É a mesma diferença que você vai ver
# entre este número e o do painel do APM.
BASE=0
for _ in 1 2 3; do
  amostra="$(curl -s -o /dev/null -w '%{time_total}' --max-time 10 "$URL/health" 2>/dev/null || echo 0)"
  BASE="$(awk -v a="$amostra" -v b="$BASE" 'BEGIN{printf "%d", (a*1000 > b ? a*1000 : b)}')"
done
printf '  loja respondendo · linha de base da rede: %sms\n' "$BASE"
printf '  as faixas abaixo já descontam essa linha de base\n\n'

ULTIMO=$(date +%s)
while [ "$(date +%s)" -lt "$FIM" ]; do
  read -r metodo rota <<< "$(sortear)"
  disparar "$metodo" "$rota" &
  sleep "$INTERVALO"

  if [ $(( $(date +%s) - ULTIMO )) -ge 15 ]; then
    LINHA="$(percentis "$TMP/r")"
    printf '  %s\n' "$LINHA"

    # Se o p50 sobe de janela em janela, o que você está medindo é FILA, não a
    # aplicação. Avisar aqui evita a conclusão errada de que a loja ficou lenta.
    P50_AGORA="$(printf '%s' "$LINHA" | sed -n 's/.*p50 \([0-9]*\)ms.*/\1/p')"
    if [ -n "${P50_ANTES:-}" ] && [ -n "$P50_AGORA" ] \
       && [ "$P50_AGORA" -gt $((P50_ANTES * 15 / 10)) ]; then
      printf '\033[1;33m  ! o p50 está subindo: isso é fila, não a aplicação\033[0m\n'
      printf '\033[2m    baixe o --rps, ou suba réplicas: kubectl -n apm-lab scale deploy/loja --replicas=4\033[0m\n'
    fi
    P50_ANTES="$P50_AGORA"
    ULTIMO=$(date +%s)
  fi
done

printf '\n  esperando as últimas respostas\n'
wait

printf '\n\033[1;35m▸ resumo\033[0m\n'
printf '  %s\n' "$(percentis "$TMP/r")"
printf '\n  distribuição por faixa, descontada a rede (%sms):\n' "$BASE"
awk -v base="$BASE" '{
  t = $1 - base
  if (t < 0) t = 0
  if (t < 450) r++; else if (t < 1100) m++; else l++
} END {
  printf "    caminho direto, abaixo de 450ms .. %d\n", r
  printf "    com o buraco, 450 a 1100ms ....... %d\n", m
  printf "    cauda, acima de 1100ms ........... %d\n", l
}' "$TMP/r"
printf '\n  Compare com o painel do APM: os números devem bater.\n\n'

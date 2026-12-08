# =============================================================================
# O que fala com o cluster: credencial, implantação e balanceador
# =============================================================================

# ------------------------------------------------------------------ segredo
# A credencial do New Relic vive num Secret, nunca em manifesto versionado nem
# em variável no Deployment. O modelo declarativo está em k8s/secret.exemplo.yaml.
criar_secret() {
  cor "configurando a credencial da telemetria"
  kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # Caminho declarativo: se existir um k8s/secret.yaml preenchido, ele manda.
  if [ -f "$DIR/k8s/secret.yaml" ]; then
    kubectl apply -f "$DIR/k8s/secret.yaml" >/dev/null
    ok "Secret aplicado de k8s/secret.yaml"
    conferir_dns_do_endpoint "$(kubectl -n "$NAMESPACE" get secret telemetria \
      -o jsonpath='{.data.OTEL_EXPORTER_OTLP_ENDPOINT}' 2>/dev/null | base64 -d 2>/dev/null)"
    return
  fi

  if [ -z "${NEW_RELIC_LICENSE_KEY:-}" ]; then
    aviso "sem credencial: a aplicação sobe e a telemetria NÃO sai"
    nota "dois caminhos para ligar, sem reconstruir imagem:"
    nota "  export NEW_RELIC_LICENSE_KEY=...  &&  ./cluster.sh app"
    nota "  cp k8s/secret.exemplo.yaml k8s/secret.yaml, edite e rode ./cluster.sh app"
    return
  fi

  local endpoint="${OTLP_ENDPOINT:-https://otlp.nr-data.net}"
  kubectl -n "$NAMESPACE" create secret generic telemetria \
    --from-literal=OTEL_EXPORTER_OTLP_ENDPOINT="$endpoint" \
    --from-literal=OTEL_EXPORTER_OTLP_HEADERS="api-key=$NEW_RELIC_LICENSE_KEY" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  ok "Secret criado · telemetria indo para $endpoint"
  conferir_dns_do_endpoint "$endpoint"
}

# O domínio de ingestão cai em lista de bloqueio de DNS com frequência.
# Avisar aqui é melhor que descobrir no meio da aula que nada chegou.
conferir_dns_do_endpoint() {
  local endpoint="${1:-}" host ip
  [ -n "$endpoint" ] || return 0
  host="${endpoint#*://}"; host="${host%%/*}"; host="${host%%:*}"
  ip="$(getent hosts "$host" 2>/dev/null | awk '{print $1}' | head -1)"
  if [ -z "$ip" ] || [ "$ip" = "0.0.0.0" ] || [ "$ip" = "::" ]; then
    aviso "$host não resolve neste computador (ou resolve para 0.0.0.0)"
    nota "é bloqueio de DNS local, comum em listas de rastreadores."
    nota "do cluster costuma funcionar: a resolução acontece na AWS."
  fi
}

# ------------------------------------------------------------------ aplicação
implantar() {
  cor "implantando a aplicação"
  # kustomize compõe os manifestos; o sed só troca o nome da imagem, que é a
  # única coisa que depende da conta.
  kubectl kustomize "$DIR/k8s" \
    | sed -e "s|LOJA_IMAGEM|$IMAGEM_LOJA|" -e "s|CATALOGO_IMAGEM|$IMAGEM_CATALOGO|" \
    | kubectl apply -f - >/dev/null || erro "falhou ao aplicar os manifestos"

  # Força releitura do Secret e da imagem nova, que têm a mesma tag.
  kubectl -n "$NAMESPACE" rollout restart deploy/loja deploy/catalogo >/dev/null 2>&1 || true

  cor "esperando os pods"
  kubectl -n "$NAMESPACE" rollout status deploy/catalogo --timeout=240s || erro "catalogo não subiu"
  kubectl -n "$NAMESPACE" rollout status deploy/loja --timeout=240s || erro "loja não subiu"
  ok "aplicação de pé"
  kubectl -n "$NAMESPACE" get pods --no-headers | awk '{printf "    %-34s %-10s %s\n", $1, $2, $3}'
}

endereco() {
  kubectl -n "$NAMESPACE" get svc loja \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true
}

esperar_balanceador() {
  cor "esperando o balanceador"
  nota "a AWS leva de 2 a 4 minutos para publicar o nome e aceitar tráfego"
  local i=0 host=""
  while [ "$i" -lt 60 ]; do
    host="$(endereco)"
    [ -n "$host" ] && break
    sleep 10; i=$((i + 1)); printf '.'
  done
  echo
  [ -n "$host" ] || { aviso "ainda sem endereço. Rode ./cluster.sh url em alguns minutos"; return; }
  ok "http://$host"

  i=0
  while [ "$i" -lt 36 ]; do
    if curl -sf -m 5 "http://$host/health" >/dev/null 2>&1; then
      ok "a loja respondeu"
      return
    fi
    sleep 10; i=$((i + 1)); printf '.'
  done
  echo
  aviso "o endereço existe mas ainda não responde: o DNS do balanceador demora a propagar"
  nota "tente em 2 minutos: curl -I http://$host/health"
}

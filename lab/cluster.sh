#!/usr/bin/env bash
# =============================================================================
# Laboratório de APM · cluster EKS no AWS Academy
# =============================================================================
#   ./cluster.sh up        cria cluster, nós, imagens e sobe a aplicação
#   ./cluster.sh app       reconstrói as imagens e reimplanta (rápido)
#   ./cluster.sh url       o endereço público da loja
#   ./cluster.sh status    o que está de pé
#   ./cluster.sh carga     dispara carga contra a loja publicada
#   ./cluster.sh down      derruba tudo, na ordem certa
#
# Este arquivo só roteia. A lógica está em lib/:
#   lib/comum.sh   parâmetros, mensagens e guardas
#   lib/aws.sh     rede, cluster, node group e ECR
#   lib/app.sh     Secret, implantação e balanceador
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/comum.sh
. "$DIR/lib/comum.sh"
# shellcheck source=lib/aws.sh
. "$DIR/lib/aws.sh"
# shellcheck source=lib/app.sh
. "$DIR/lib/app.sh"

cmd_up() {
  guardas
  descobrir_rede
  criar_cluster
  criar_nodegroup
  construir_imagens
  criar_secret
  implantar
  esperar_balanceador
  resumo
}

cmd_app() {
  guardas
  $AWS eks update-kubeconfig --name "$CLUSTER" >/dev/null \
    || erro "cluster $CLUSTER não encontrado. Rode ./cluster.sh up"
  construir_imagens
  criar_secret
  implantar
  cor "endereço"; cmd_url
}

cmd_url() {
  local host; host="$(endereco)"
  [ -n "$host" ] && echo "http://$host" || echo "balanceador ainda sem endereço"
}

cmd_status() {
  cor "cluster"
  $AWS eks describe-cluster --name "$CLUSTER" \
    --query 'cluster.{nome:name,versao:version,status:status}' --output table 2>/dev/null \
    || { aviso "cluster $CLUSTER não existe"; return; }
  cor "nós";        kubectl get nodes 2>/dev/null || true
  cor "aplicação";  kubectl -n "$NAMESPACE" get deploy,pod,svc 2>/dev/null || true
  cor "endereço";   cmd_url
}

cmd_carga() {
  local host; host="$(endereco)"
  [ -n "$host" ] || erro "a loja não tem endereço ainda"
  cor "disparando carga contra http://$host"
  # chamado por bash, e não pelo bit de execução, que clone perde com facilidade
  exec bash "$DIR/carga.sh" --url "http://$host" "$@"
}

cmd_down() {
  guardas
  $AWS eks update-kubeconfig --name "$CLUSTER" >/dev/null 2>&1 || true

  cor "derrubando na ordem certa"
  nota "o Service sai primeiro: senão o balanceador fica órfão, e cobrando"
  if kubectl -n "$NAMESPACE" get svc loja >/dev/null 2>&1; then
    kubectl -n "$NAMESPACE" delete svc loja --timeout=180s >/dev/null 2>&1 || true
    ok "Service e balanceador removidos"
    sleep 20
  fi
  kubectl delete namespace "$NAMESPACE" --timeout=180s >/dev/null 2>&1 || true

  local ng="${CLUSTER}-ng"
  if $AWS eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$ng" >/dev/null 2>&1; then
    cor "apagando o node group"
    $AWS eks delete-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$ng" >/dev/null
    $AWS eks wait nodegroup-deleted --cluster-name "$CLUSTER" --nodegroup-name "$ng" || true
    ok "node group apagado"
  fi

  if $AWS eks describe-cluster --name "$CLUSTER" >/dev/null 2>&1; then
    cor "apagando o cluster"
    $AWS eks delete-cluster --name "$CLUSTER" >/dev/null
    $AWS eks wait cluster-deleted --name "$CLUSTER" || true
    ok "cluster apagado"
  fi

  cor "o que sobrou de propósito"
  nota "repositórios no ECR (apagar: aws ecr delete-repository --force --repository-name ...)"
  for s in $SERVICOS; do nota "  $ECR_PREFIXO-$s"; done
  nota "confira se não ficou balanceador cobrando:"
  nota "  aws elb describe-load-balancers --region $REGIAO --query 'LoadBalancerDescriptions[].DNSName'"
}

resumo() {
  cat <<FIM

$(printf '\033[1;35m▸ pronto\033[0m')

  Loja ........ $(cmd_url)
  Cluster ..... $CLUSTER ($K8S_VERSION) em $REGIAO
  Namespace ... $NAMESPACE

  Abra a loja e clique em um cenário por vez. Depois procure o trace no APM.
  A ordem da aula: finalizar, carrinho, produtos, relatório.

  Carga, para o histograma encher:   ./cluster.sh carga --rps 10 --minutos 15
  No fim, para não gastar crédito:   ./cluster.sh down

FIM
}

case "${1:-}" in
  up)     cmd_up ;;
  app)    cmd_app ;;
  url)    cmd_url ;;
  status) cmd_status ;;
  carga)  shift; cmd_carga "$@" ;;
  down)   cmd_down ;;
  *)      sed -n '3,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
esac

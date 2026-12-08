# =============================================================================
# Funções comuns: parâmetros, mensagens e guardas
# =============================================================================
# Sourceado pelo cluster.sh. Nada aqui executa sozinho.
# =============================================================================

# ------------------------------------------------------------------ parâmetros
# Tudo configurável por variável de ambiente, com padrão seguro.
CLUSTER="${CLUSTER:-apm-lab}"
K8S_VERSION="${K8S_VERSION:-1.36}"       # 1.37 também está disponível no EKS
REGIAO="${REGIAO:-us-east-1}"
ROLE="${ROLE:-LabRole}"                  # a role do Academy: cluster e nós
TIPO_NO="${TIPO_NO:-t3.medium}"          # t3.micro não cabe: poucos IPs por nó
NOS="${NOS:-2}"
NAMESPACE="${NAMESPACE:-apm-lab}"
ECR_PREFIXO="${ECR_PREFIXO:-apm-lab}"    # vira apm-lab-loja e apm-lab-catalogo
TAG="${TAG:-1.0.0}"
# AZs que o EKS recusa em algumas contas
AZ_BLOQUEADAS="${AZ_BLOQUEADAS:-us-east-1e}"

AWS="aws --region $REGIAO"
SERVICOS="loja catalogo"

# ------------------------------------------------------------------ mensagens
cor()   { printf '\n\033[1;35m▸ %s\033[0m\n' "$*"; }
nota()  { printf '\033[2m  %s\033[0m\n' "$*"; }
ok()    { printf '\033[0;32m  ✓ %s\033[0m\n' "$*"; }
aviso() { printf '\033[1;33m  ! %s\033[0m\n' "$*"; }
erro()  { printf '\033[0;31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ guardas
# Tudo o que pode dar errado em 15 minutos de criação é conferido em 15 segundos.
guardas() {
  cor "conferindo o ambiente"

  for c in aws kubectl docker; do
    command -v "$c" >/dev/null 2>&1 || erro "$c não está instalado"
  done
  ok "aws, kubectl e docker presentes"

  CONTA="$($AWS sts get-caller-identity --query Account --output text 2>/dev/null)" \
    || erro "sessão da AWS inválida ou expirada. Pegue a credencial em Lab > AWS Details"
  ok "conta $CONTA em $REGIAO"
  nota "identidade: $($AWS sts get-caller-identity --query Arn --output text)"

  ROLE_ARN="$($AWS iam get-role --role-name "$ROLE" --query 'Role.Arn' --output text 2>/dev/null)" \
    || erro "role $ROLE não encontrada. No Academy ela se chama LabRole"
  ok "role $ROLE encontrada"

  docker info >/dev/null 2>&1 || erro "o docker não está respondendo"
  ok "docker respondendo"

  aviso "a sessão do Academy expira: se morrer no meio, rode ./cluster.sh down e recomece"
  conferir_kubectl
}

# kubectl muito mais antigo que o cluster dá erro estranho em vez de erro claro
conferir_kubectl() {
  local menor alvo
  menor="$(kubectl version --client -o json 2>/dev/null \
           | sed -n 's/.*"minor": *"\([0-9]*\)".*/\1/p' | head -1)"
  alvo="${K8S_VERSION#*.}"
  [ -n "$menor" ] || return 0
  if [ "$((alvo - menor))" -gt 1 ] 2>/dev/null; then
    aviso "kubectl 1.$menor contra cluster $K8S_VERSION: diferença maior que uma versão menor"
    nota "para baixar o compatível nesta pasta:"
    nota "  curl -sLO https://dl.k8s.io/release/\$(curl -sL https://dl.k8s.io/release/stable-$K8S_VERSION.txt)/bin/linux/amd64/kubectl"
    nota "  chmod +x kubectl && export PATH=\"\$PWD:\$PATH\""
  fi
}

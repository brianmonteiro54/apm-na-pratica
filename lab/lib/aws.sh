# =============================================================================
# O que fala com a AWS: rede, cluster, node group e registro de imagens
# =============================================================================

# ------------------------------------------------------------------ rede
# Usa a VPC default. Pega uma subnet por zona, descartando as AZs que o EKS
# recusa. Uma subnet por zona é o bastante, e evita espalhar nó sem motivo.
descobrir_rede() {
  cor "descobrindo a rede na VPC default"

  VPC="$($AWS ec2 describe-vpcs --filters Name=isDefault,Values=true \
          --query 'Vpcs[0].VpcId' --output text)"
  [ "$VPC" != "None" ] || erro "esta conta não tem VPC default. Crie com: aws ec2 create-default-vpc"
  ok "VPC default: $VPC"

  local todas vistas="" id az
  todas="$($AWS ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" \
            --query 'Subnets[].[SubnetId,AvailabilityZone]' --output text)"

  SUBNETS=""
  while read -r id az; do
    [ -n "${id:-}" ] || continue
    case " $AZ_BLOQUEADAS " in *" $az "*) nota "descartando $az (não suportada)"; continue ;; esac
    case " $vistas " in *" $az "*) continue ;; esac
    vistas="$vistas $az"
    SUBNETS="$SUBNETS $id"
  done <<< "$todas"

  SUBNETS="$(echo "$SUBNETS" | xargs)"
  local quantas; quantas="$(echo "$SUBNETS" | wc -w)"
  [ "$quantas" -ge 2 ] || erro "o EKS exige subnets em 2 zonas no mínimo; achei $quantas"
  SUBNETS_CSV="$(echo "$SUBNETS" | tr ' ' ',')"
  ok "$quantas subnets, uma por zona: $SUBNETS"
}

# ------------------------------------------------------------------ cluster
criar_cluster() {
  if $AWS eks describe-cluster --name "$CLUSTER" >/dev/null 2>&1; then
    ok "cluster $CLUSTER já existe"
  else
    cor "criando o cluster $CLUSTER ($K8S_VERSION)"
    nota "10 a 15 minutos. Não feche o terminal."
    $AWS eks create-cluster \
      --name "$CLUSTER" \
      --kubernetes-version "$K8S_VERSION" \
      --role-arn "$ROLE_ARN" \
      --resources-vpc-config "subnetIds=$SUBNETS_CSV,endpointPublicAccess=true,endpointPrivateAccess=true" \
      --access-config "authenticationMode=API_AND_CONFIG_MAP,bootstrapClusterCreatorAdminPermissions=true" \
      --tags "projeto=apm-lab,origem=live-postech" \
      --query 'cluster.status' --output text >/dev/null \
      || erro "falhou ao criar o cluster. Se a mensagem citou 'unsupported availability zone', acrescente a AZ em AZ_BLOQUEADAS"
  fi

  cor "esperando o cluster ficar ativo"
  $AWS eks wait cluster-active --name "$CLUSTER" || erro "o cluster não ficou ativo"
  ok "cluster ativo"

  $AWS eks update-kubeconfig --name "$CLUSTER" >/dev/null
  ok "kubeconfig escrito · contexto $(kubectl config current-context)"
}

criar_nodegroup() {
  local ng="${CLUSTER}-ng"
  if $AWS eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "$ng" >/dev/null 2>&1; then
    ok "node group $ng já existe"
  else
    cor "criando o node group ($NOS x $TIPO_NO) com a $ROLE"
    nota "no Academy não se cria role: o nó usa a mesma role do cluster"
    $AWS eks create-nodegroup \
      --cluster-name "$CLUSTER" \
      --nodegroup-name "$ng" \
      --node-role "$ROLE_ARN" \
      --subnets $SUBNETS \
      --instance-types "$TIPO_NO" \
      --ami-type AL2023_x86_64_STANDARD \
      --scaling-config "minSize=$NOS,maxSize=$NOS,desiredSize=$NOS" \
      --disk-size 20 \
      --tags "projeto=apm-lab" \
      --query 'nodegroup.status' --output text >/dev/null \
      || erro "falhou ao criar o node group"
  fi

  cor "esperando os nós entrarem"
  nota "mais 3 a 5 minutos"
  $AWS eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "$ng" \
    || erro "o node group não ficou ativo"
  kubectl wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
  ok "$(kubectl get nodes --no-headers | wc -l) nó(s) pronto(s)"
  kubectl get nodes --no-headers | awk '{printf "    %-46s %-8s %s\n", $1, $2, $5}'
}

# ------------------------------------------------------------------ imagens
# Um repositório por serviço, que é a convenção. As camadas de base são as
# mesmas, então o segundo envio é rápido.
construir_imagens() {
  CONTA="${CONTA:-$($AWS sts get-caller-identity --query Account --output text)}"
  REGISTRO="$CONTA.dkr.ecr.$REGIAO.amazonaws.com"

  cor "preparando os repositórios no ECR"
  local s
  for s in $SERVICOS; do
    $AWS ecr describe-repositories --repository-names "$ECR_PREFIXO-$s" >/dev/null 2>&1 \
      || $AWS ecr create-repository --repository-name "$ECR_PREFIXO-$s" \
           --image-scanning-configuration scanOnPush=true >/dev/null
    ok "$REGISTRO/$ECR_PREFIXO-$s"
  done

  cor "autenticando o docker no ECR"
  $AWS ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRO" >/dev/null 2>&1 \
    || erro "falhou a autenticação no ECR"
  ok "autenticado"

  for s in $SERVICOS; do
    cor "construindo e enviando $s"
    docker build -q -t "$REGISTRO/$ECR_PREFIXO-$s:$TAG" "$DIR/app/$s" >/dev/null \
      || erro "falhou ao construir $s"
    docker push -q "$REGISTRO/$ECR_PREFIXO-$s:$TAG" >/dev/null \
      || erro "falhou ao enviar $s"
    ok "$s enviado"
  done

  IMAGEM_LOJA="$REGISTRO/$ECR_PREFIXO-loja:$TAG"
  IMAGEM_CATALOGO="$REGISTRO/$ECR_PREFIXO-catalogo:$TAG"
}

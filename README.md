# Laboratório · APM na Prática

Uma loja instrumentada com OpenTelemetry, rodando num cluster EKS criado do
zero, com cada rota reproduzindo um cenário dos slides. E reproduzindo **de
verdade**: a lentidão nasce do comportamento do código, não de um truque no
gerador de carga. É isso que faz o trace **explicar** a cauda do p99 em vez de
só confirmar que ela existe.

```
lab/
├── cluster.sh                 entrypoint: só roteia comandos
├── carga.sh                   gerador de carga, em shell e curl
├── lib/
│   ├── comum.sh               parâmetros, mensagens e guardas
│   ├── aws.sh                 rede, cluster, node group e ECR
│   └── app.sh                 Secret, implantação e balanceador
├── app/
│   ├── loja/                  a aplicação da aula
│   │   ├── Dockerfile
│   │   ├── requirements.txt
│   │   ├── wsgi.py            ponto de entrada do gunicorn
│   │   └── loja/
│   │       ├── __init__.py    fábrica da aplicação
│   │       ├── rotas.py       as rotas, uma por cenário
│   │       ├── cenarios.py    estado e distribuição de latência
│   │       ├── spans.py       ajudantes de instrumentação
│   │       ├── templates/     index.html
│   │       └── static/        estilo.css e loja.js
│   └── catalogo/              o serviço do outro lado da chamada
└── k8s/
    ├── kustomization.yaml     compõe tudo: kubectl apply -k
    ├── namespace.yaml
    ├── secret.exemplo.yaml         MODELO da credencial
    ├── catalogo-deployment.yaml
    ├── catalogo-service.yaml
    ├── loja-deployment.yaml
    └── loja-service.yaml
```

Um arquivo por responsabilidade, de propósito: shell separado de lógica de AWS
e de cluster, aplicação separada da interface, e um manifesto por recurso do
Kubernetes.

---

## A arquitetura

```
        navegador
            │
            ▼
   Service LoadBalancer  (balanceador criado pelo próprio EKS)
            │
            ▼
   ┌──────────────────┐        HTTP         ┌──────────────────┐
   │      loja        │ ──────────────────► │     catalogo     │
   │  1 réplica       │  propaga trace_id   │   1 réplica      │
   │  1 worker        │                     │   2 workers      │
   └────────┬─────────┘                     └─────────┬────────┘
            │                                         │
            └──────────────┬──────────────────────────┘
                           │  OTLP (http/protobuf)
                           ▼
                    New Relic  (ou qualquer backend OTLP)
```

Dois serviços, e não um, por dois motivos pedagógicos: o **mapa de serviços**
só tem aresta se existirem dois, e a **propagação de contexto** só é visível
quando o span filho nasce em outro processo carregando o mesmo `trace_id`.

Não há agente nem coletor no meio. A aplicação fala OTLP direto com o backend,
que é o caminho mais curto e o que prova a frase da aula: a instrumentação é a
mesma, o destino é configuração.

**Por que a loja tem uma réplica e um worker.** O estado dos cenários (atraso no
pagamento, taxa de erro, tamanho do N mais 1) vive em memória, no processo. Com
duas réplicas, ou com dois workers do gunicorn, o `POST /_cenario` altera só
quem atendeu e o resto do tráfego continua como estava. Isso apareceu no teste:
com 100% de erro configurado, só 2 de 6 requisições falhavam. Capacidade não
sofre, porque a aplicação passa o tempo esperando e quem dá capacidade nesse
caso é thread: são 32 por processo.

---

## Antes de começar

| ferramenta | por que |
|---|---|
| sessão ativa do **AWS Academy** | o script confere na primeira linha |
| **aws cli** v2 | cria cluster, node group e ECR |
| **kubectl** | aplica os manifestos, com kustomize nativo |
| **docker** | constrói as duas imagens |

```bash
aws sts get-caller-identity     # tem de responder antes de qualquer coisa
```

### Atenção ao relógio

O cluster leva de **10 a 15 minutos** para ficar ativo, mais **3 a 5** para os
nós entrarem, mais **2 a 4** para o balanceador publicar. A sessão do Academy
dura poucas horas. Comece com folga: se a credencial morrer no meio, rode
`./cluster.sh down` e recomece, porque cluster pela metade não conserta.

### Versão do Kubernetes

O padrão é **1.36**, a anterior em suporte padrão. A 1.37 também está
disponível no EKS:

```bash
K8S_VERSION=1.37 ./cluster.sh up
```

Se o seu `kubectl` for mais de uma versão menor mais antigo que o cluster, o
script avisa e mostra o comando para baixar o compatível.

---

## As três restrições do Academy, e o que elas obrigaram

Isto é o coração do script, e vale ler antes de mexer nele.

### 1 · Não se cria IAM role

O cluster **e** o node group reusam a `LabRole`, que já existe na conta:

```bash
--role-arn  arn:aws:iam::CONTA:role/LabRole   # control plane
--node-role arn:aws:iam::CONTA:role/LabRole   # nós
```

Em projeto de verdade são roles separadas, com o mínimo de permissão para cada
papel. Aqui é a mesma porque é a única.

### 2 · Nada de eksctl

O `eksctl` cria stacks de CloudFormation e, no caminho, tenta criar IAM roles.
No Academy ele falha no meio e deixa sobra para limpar na mão. O script usa
**AWS CLI pura**.

### 3 · Nada de Ingress, e esse ponto merece explicação

O pedido original era ingress. Duas descobertas mudaram a decisão:

- o **ingress-nginx foi aposentado** pelo projeto Kubernetes em março de 2026.
  Não há mais correção de bug nem de segurança, e a própria documentação do EKS
  recomenda planejar a saída dele
- o **AWS Load Balancer Controller** exige IAM, por IRSA ou pod identity. Sem
  poder criar role nem provedor OIDC, ele não sobe

Sobrou o caminho mais simples, que também é o mais robusto aqui: um **Service
type LoadBalancer**. Quem provisiona é o cloud controller manager que o EKS já
roda, usando a role do cluster. Zero IAM extra.

A aplicação não perde nada: todas as rotas moram no mesmo serviço, então não há
roteamento por caminho para fazer. O `catalogo` é ClusterIP e não é exposto.

> **Nunca** use `service.beta.kubernetes.io/aws-load-balancer-type: external`
> neste cluster. Esse valor entrega o Service ao AWS Load Balancer Controller,
> que não existe aqui, e o `EXTERNAL-IP` fica pendente para sempre.

---

## A credencial do New Relic

A chave de ingestão é **credencial**: ela dá direito de escrever na sua conta
de observabilidade. Por isso ela vive num Secret, e o Secret não é versionado.

A configuração que **não** é segredo (nome do serviço, protocolo, quais sinais
exportar, temporalidade) fica no `ENV` do Dockerfile, não em manifesto. O
critério é de quem a informação é propriedade:

| informação | onde mora | por que |
|---|---|---|
| nome do serviço, protocolo, exportadores | `ENV` do Dockerfile | é propriedade da imagem e não muda de ambiente para ambiente |
| endereço de ingestão e credencial | Secret | muda com a conta e com a região, e um deles é segredo |
| nome do pod e atributos de recurso | `env` do Deployment | só o Kubernetes sabe |

Variável no `ENV` continua sobrescrevível pelo Deployment, então nada se perde.
E o Deployment fica com três variáveis em vez de doze, que é o que se quer ler
às duas da manhã.

### Caminho 1 · pelo script, recomendado

```bash
export NEW_RELIC_LICENSE_KEY="sua-chave-de-ingestao"
# conta na Europa? export OTLP_ENDPOINT=https://otlp.eu01.nr-data.net
./cluster.sh up        # ou ./cluster.sh app, se o cluster já existe
```

### Caminho 2 · declarativo

```bash
cp k8s/secret.exemplo.yaml k8s/secret.yaml
# edite os dois valores
./cluster.sh app       # se existir k8s/secret.yaml, ele tem prioridade
```

`k8s/secret.yaml` está no `.gitignore`. Onde achar a chave: **New Relic →
Administration → API keys → tipo Ingest, License**.

### Sem credencial o laboratório funciona

Os dois Deployments leem o Secret com `optional: true`. Sem a chave, a
aplicação sobe igual e só a telemetria não sai. Para ligar depois, sem
reconstruir imagem: `export NEW_RELIC_LICENSE_KEY=... && ./cluster.sh app`.

### Uma armadilha de DNS que custa uma hora

`otlp.nr-data.net` aparece em listas de bloqueio de rastreadores. Nesta máquina
o resolvedor devolve `0.0.0.0`, enquanto uma consulta direta ao 1.1.1.1 devolve
o endereço real. Quando isso acontece, nada sai e o sintoma é um tempo esgotado
genérico no log. O script confere e avisa.

```bash
getent hosts otlp.nr-data.net        # 0.0.0.0 é bloqueio local
curl -I https://otlp.nr-data.net     # travou? é o DNS
```

Do cluster costuma funcionar, porque a resolução acontece na AWS.

---

## Subindo

```bash
cd lab
export NEW_RELIC_LICENSE_KEY="..."
./cluster.sh up
```

| passo | o que faz | tempo |
|---|---|---|
| guardas | ferramentas, sessão, `LabRole`, docker e versão do kubectl | 15s |
| rede | VPC default, uma subnet por zona, descartando AZ não suportada | 5s |
| cluster | `create-cluster` com a `LabRole` | 10 a 15 min |
| node group | 2 × `t3.medium`, AMI AL2023, com a `LabRole` | 3 a 5 min |
| imagens | dois repositórios no ECR, constrói e envia loja e catálogo | 2 a 3 min |
| credencial | cria o Secret e confere o DNS do endpoint | 5s |
| aplicação | `kubectl apply -k` e espera os pods | 1 min |
| balanceador | espera o endereço e a primeira resposta | 2 a 4 min |

Tudo é **idempotente**: se parar no meio, rode de novo e ele continua. E tudo é
configurável por variável de ambiente:

```bash
CLUSTER=minha-aula K8S_VERSION=1.37 TIPO_NO=t3.large NOS=3 ./cluster.sh up
```

### Os outros comandos

```bash
./cluster.sh app       # mudou o código? reconstrói e reimplanta em ~3 min
./cluster.sh url       # o endereço público da loja
./cluster.sh status    # cluster, nós, pods e endereço
./cluster.sh carga     # dispara carga contra a loja publicada
./cluster.sh down      # derruba tudo, na ordem certa
```

> `t3.micro` não serve. Com o CNI da AWS, o número de pods por nó depende dos
> IPs da instância, e a `micro` não tem IPs para o sistema e a aplicação.

---

## A interface

A loja não é uma página de exemplo: ela é o roteiro da demonstração.

- **cinco cartões numerados**, na ordem da aula, com atalho no topo
- cada cartão dispara **tráfego de verdade**: 1, 15, 25, 40 ou 60 requisições
- o resultado aparece em **formato de tráfego**: uma barra por requisição,
  altura pela duração e cor pela faixa. Azul é o caminho direto, âmbar é quem
  pegou o buraco sem span, vermelho é cauda, rosa é erro
- abaixo de cada resultado, o bloco **onde olhar no New Relic**: o caminho exato
  do menu, o que procurar na tela e uma consulta NRQL que se copia com um clique
- a página mede a **latência da rede** até a loja ao abrir, e desconta das
  faixas. Sem isso, medindo de um notebook, toda requisição rápida parece lenta

O rodapé mostra qual pod respondeu, porque o estado dos cenários é por processo.

### Os nomes de span, para procurar no APM

Capturados da aplicação de verdade, com o exportador de console:

| serviço | span | tipo |
|---|---|---|
| loja | `POST /finalizar`, `GET /carrinho`, `GET /produtos`, `GET /relatorio` | servidor |
| loja | `validar_pedido`, `validar`, `montar_resposta` | interno |
| loja | `pagamento` | cliente, com `peer.service` |
| loja | `SELECT carrinho`, `SELECT item`, `INSERT pedido` | cliente, com `db.*` |
| loja | `GET` | cliente HTTP, a chamada ao catálogo |
| catalogo | `GET /itens`, `GET /estoque`, `GET /frete` | servidor |
| catalogo | `SELECT itens`, `SELECT estoque`, `SELECT frete` | cliente |

Atributos de negócio que valem filtrar: `loja.caminho` (`direto` ou
`com-recalculo`), `pedido.id`, `pagamento.espera_ms`, `carrinho.corrigido`,
`carrinho.itens`, `produtos.paralelo`, `relatorio.linhas`, `db.item_id`.

> **O `db.statement` é parametrizado**, com `%s` no lugar do valor. Isso é o que
> faz o N mais 1 aparecer no painel de bancos como **uma consulta chamada 50
> vezes**, e não como 50 consultas diferentes. Interpolar o valor ali destrói a
> agregação, e foi um defeito que só apareceu quando li os spans de verdade.

## Os cenários, e onde olhar em cada um

Abra a loja no navegador. Cada cartão dispara um cenário. **Clique um por vez**
e procure o trace antes de passar ao próximo.

Os números abaixo foram **medidos** em duas situações: em contêiner local e no
cluster EKS pelo endereço público. A diferença entre as duas colunas é rede: do
notebook até `us-east-1` são cerca de **420ms**, e é por isso que `carga.sh`
mede a linha de base e desconta.

| cenário | local | pela AWS | o que o slide diz |
|---|---|---|---|
| finalizar, caminho direto | 409ms | 827ms | varia |
| carrinho com N mais 1 | 1490ms | 1859ms | 1,9s |
| carrinho corrigido | 102ms | 462ms | 560ms |
| produtos em sequência | 584ms | 944ms | 620ms |
| produtos em paralelo | 221ms | 620ms | 240ms |
| relatório | 335ms | 820ms | - |

E a distribuição sob carga, 942 requisições a 8 req/s pela AWS, com a rede já
descontada (332ms): **p50 528ms, p95 1697ms, p99 3306ms**, zero erro, e as três
faixas em 340 pelo caminho direto, 465 com o buraco e 137 na cauda.

O slide 12 fala de p95 em 1,2s e p99 em 3,4s. O laboratório entrega 1,6s e
3,1s, com a mesma forma de distribuição: um monte principal, um segundo monte
de quem pegou o buraco, e uma cauda. É isso que torna o exemplar do p99 útil,
porque o trace que ele abre explica em qual dos dois caminhos a requisição
caiu, pelo atributo `loja.caminho`.

### Slide 08 · a cascata, e o buraco sem span

`POST /finalizar` · medido: **409ms** no caminho rápido, com cauda acima de 2s

A requisição faz: `validar_pedido` (22ms), chama o catálogo por HTTP (que
consulta o banco, 170ms), chama o pagamento (duração sorteada) e grava
(`INSERT`, 52ms).

Entre o pagamento e o `INSERT` existem **490ms de trabalho fora de qualquer
span**, de propósito, em 20% das requisições. No trace isso aparece como tempo
que ninguém explica: o buraco do slide 8.

Como só acontece em parte das chamadas, o histograma fica com **dois montes**, e
monte duplo é a assinatura de dois caminhos no código. É um achado que vale
comentar na aula, e o atributo `loja.caminho` no span diz qual caminho foi.

```sql
SELECT percentile(duration.ms, 50, 95, 99) FROM Span
WHERE service.name = 'loja' AND name = 'POST /finalizar' SINCE 30 minutes ago
```

### Slide 10 · o N mais 1

`GET /carrinho` · medido: **1490ms** com o problema, **102ms** corrigido

Sem correção, 50 spans `SELECT item` de 28ms cada: o pente. Com
`?corrigido=1`, uma consulta só, com JOIN.

```sql
SELECT count(*) FROM Span
WHERE service.name = 'loja' AND name = 'SELECT item'
FACET trace.id SINCE 30 minutes ago
```

### Slide 09 · em sequência ou ao mesmo tempo

`GET /produtos` · medido: **584ms** em sequência, **221ms** em paralelo

O slide diz 620ms e 240ms. Três chamadas independentes ao catálogo: em degrau
contra alinhadas.

Vale mostrar o código desta rota. O contexto do OpenTelemetry é **por thread**:
sem anexá-lo na thread nova, as três chamadas nascem sem pai e o trace aparece
quebrado. A aplicação funciona e só a telemetria sai errada, que é o pior tipo
de defeito. Está comentado em `app/loja/loja/rotas.py`.

### Slide 18 · do gargalo à função

`GET /relatorio` · medido: **335ms**, e `?linhas=30000` pesa bem mais

Serialização repetida dentro de um span **sem filho nenhum**. O trace diz que o
span levou 335ms e não diz por quê. É aí que entraria o profiling.

**Com Python e OTLP puro não há flame graph no New Relic.** Perfil não chega por
esse caminho; lá depende do agente da linguagem. Três saídas:

1. usar este cenário como demonstração **negativa**: mostrar que o trace parou
   e explicar o que o profiling resolveria. Honesto, e custa zero
2. rodar a stack local do pacote de observabilidade com **Pyroscope** só para
   este slide
3. reescrever a aplicação em Java ou Go, onde o agente deles dá profiling

### Slide 16 · a falha que vem de fora

No painel da própria loja, ajuste e clique em Aplicar:

| campo | o que faz |
|---|---|
| atraso no pagamento (ms) | soma atraso fixo ao span do pagamento |
| erro no pagamento (%) | porcentagem que falha com status de erro no span |
| itens no carrinho | quantas consultas o N mais 1 dispara |
| cauda lenta (%) | porcentagem que cai na distribuição lenta |
| buraco sem span (%) | porcentagem que passa pelo trecho sem instrumentação |

Também dá pela API, que é o que o roteiro usa ao vivo:

```bash
URL="$(./cluster.sh url)"
curl -s -X POST "$URL/_cenario" -H 'content-type: application/json' \
  -d '{"pagamento_lento_ms":1500,"pagamento_erro_pct":20}'
curl -s "$URL/_estado"
curl -s -X POST "$URL/_cenario" -H 'content-type: application/json' -d '{"restaurar":true}'
```

**Na aula, mostre nesta ordem:** o p99 da loja subindo, o mapa de serviços
pintando a aresta do pagamento, e só então o trace provando que o tempo está do
outro lado. É a sequência que ensina a separar culpa.

---

## A carga

`carga.sh` dispara requisições com `curl` em segundo plano e mede do lado de
quem chama. Controla só vazão, duração e mistura: a distribuição de latência
nasce da aplicação.

```bash
./cluster.sh carga                              # 10 req/s por 10 min
./cluster.sh carga --rps 25 --minutos 20
./cluster.sh carga --mistura n1 --rps 5 --minutos 3
./carga.sh --url http://localhost:8080 --rps 20 --minutos 2
```

Misturas: `aula` (70% finalizar, 15% produtos, 10% carrinho, 5% relatório),
`finalizar`, `n1`, `produtos`, `relatorio`.

A cada 15 segundos imprime p50, p95 e p99, e no fim mostra a distribuição por
faixa, separando o caminho direto das que pegaram o buraco e da cauda.

Duas coisas que o script faz e valem conhecer:

- **mede a linha de base da rede** antes de começar, com a rota mais leve que
  existe, e desconta esse valor das faixas. Medindo de um notebook contra
  `us-east-1` isso passa de 400ms, e sem descontar toda requisição rápida
  parece lenta
- **avisa quando o p50 sobe de janela em janela**, porque aí o que você está
  medindo é fila, não a aplicação. Aconteceu no teste: a 12 req/s com 8 slots
  de concorrência, o p50 foi de 927ms para 4089ms em três janelas. A mensagem
  sugere baixar o `--rps` ou subir réplicas

**Compare com o painel do APM: os números devem bater.** Quando não batem, a
diferença é rede, e isso também é aula.

> Suba a carga **dez minutos antes** da live. Histograma e mapa de serviços
> precisam de amostras para existir.

---

## Custo, e como não levar susto

| recurso | observação |
|---|---|
| control plane do EKS | cobra por hora, mesmo sem nó |
| 2 × `t3.medium` | cobram por hora enquanto existirem |
| balanceador | cobra por hora **e** fica órfão se você apagar o cluster antes do Service |
| ECR | cobra por armazenamento, centavos |

```bash
./cluster.sh down
```

O `down` apaga **o Service primeiro**, espera, e só então o node group e o
cluster. Essa ordem existe por um motivo: apagar o cluster antes deixa o
balanceador vivo, fora do seu campo de visão, cobrando. No fim ele mostra o
comando para conferir se sobrou algum.

---


## Boas práticas aplicadas, e as que foram deixadas de fora

Aplicadas:

- **um arquivo por responsabilidade**: shell em `lib/`, um manifesto por
  recurso, aplicação separada da interface
- **fábrica de aplicação** e blueprint no Flask, em vez de objeto global
- **kustomize nativo** do kubectl, com namespace e rótulos em um lugar só
- **contêiner sem privilégio**: usuário 10001, `runAsNonRoot`,
  `allowPrivilegeEscalation: false`, todas as capabilities removidas,
  `readOnlyRootFilesystem` com `emptyDir` só onde o gunicorn precisa escrever
- **versões fixas** em `requirements.txt` e tag de imagem explícita
- **sondas** de prontidão e de vida, com `HEALTHCHECK` também na imagem
- **segredo fora do manifesto**, com modelo documentado e `.gitignore`
- **limites de CPU e memória** nos dois serviços
- **concorrência dimensionada**: 32 threads por processo, com a conta de
  capacidade escrita no Dockerfile, porque foi um erro real no caminho

Deixadas de fora, com motivo:

- **TLS**: exigiria certificado e domínio. A aula é sobre APM
- **rede privada e NAT**: a VPC default foi um pedido explícito, e NAT cobra
  por hora
- **roles separadas por papel**: o Academy não deixa criar role
- **HPA e PodDisruptionBudget**: o laboratório tem carga controlada e dois
  pods fixos, e autoescala esconderia o efeito dos cenários

---

## Subindo na mão, num cluster EKS que já existe

Para quando o cluster foi criado na mão, pelo console ou pela CLI, e a
aplicação tem de subir sem o `cluster.sh`. É o mesmo caminho que o script
percorre depois que o cluster existe (`lib/aws.sh` e `lib/app.sh`), um comando
por vez e com o motivo de cada um. Nenhum arquivo do repositório muda, a não
ser no Auto Mode.

O roteiro supõe um cluster `ACTIVE`, com endpoint público e nós x86_64: num
node group, como os 2 × `t3.medium` que o script cria, ou em Auto Mode, com o
desvio do passo 6.

### 1 · Credencial e variáveis

As ferramentas são as da tabela de **Antes de começar**: aws cli v2, kubectl e
docker. A credencial da AWS precisa estar ativa neste terminal. No Academy, ela
vem de **Lab → AWS Details** e vai em `~/.aws/credentials`.

```bash
aws sts get-caller-identity          # tem de responder antes de qualquer coisa
```

Todos os passos usam estas variáveis, então rode tudo no mesmo terminal,
dentro de `lab/`:

```bash
cd lab
export AWS_REGION=us-east-1          # a região do cluster; a CLI lê esta variável sozinha
export AWS_PAGER=""                  # sem isto a CLI abre cada saída no less
export CLUSTER=nome-do-seu-cluster   # o nome que aparece no console do EKS
export CONTA="$(aws sts get-caller-identity --query Account --output text)"
export REGISTRO="$CONTA.dkr.ecr.$AWS_REGION.amazonaws.com"
export TAG=1.0.0
```

### 2 · O kubeconfig

Confira o cluster e peça o kubeconfig à CLI:

```bash
aws eks describe-cluster --name "$CLUSTER" --output table \
  --query 'cluster.{status:status,versao:version,endpointPublico:resourcesVpcConfig.endpointPublicAccess}'
aws eks update-kubeconfig --name "$CLUSTER" --alias "$CLUSTER"
kubectl config current-context       # tem de mostrar o nome do cluster
```

O status tem de ser `ACTIVE` e o `endpointPublico`, `True`: com endpoint só
privado, o kubectl do notebook não alcança o cluster.

O `update-kubeconfig` grava em `~/.kube/config` o endereço do cluster, o
certificado dele e um comando, `aws eks get-token`, que o kubectl roda a cada
chamada para gerar um token com a credencial da AWS daquele momento. Nenhuma
senha fica no arquivo. Por isso, quando a sessão do Academy renova, basta
trocar a credencial: o kubeconfig continua valendo. Para ver esse bloco:
`kubectl config view --minify`.

Agora, acesso e nós:

```bash
kubectl version                           # avisa se o kubectl estiver longe da versão do cluster
kubectl get nodes -L kubernetes.io/arch   # nós Ready, com a arquitetura na coluna ARCH
```

- **`Unauthorized`, ou o kubectl pedindo credencial**: a identidade da CLI não
  tem acesso ao cluster. O conserto está em **Quando algo não sobe**, no fim
  desta seção
- **nenhum nó**: ou falta criar o node group, e os pods vão ficar `Pending`, ou
  o cluster é Auto Mode, que só cria nó quando aparece pod (passo 6)
- **aviso de versão**: o kubectl só tem suporte a uma versão menor de distância
  do cluster. Para baixar o compatível nesta pasta, que o `.gitignore` já
  ignora, troque `1.36` pela versão que o `describe-cluster` mostrou:

```bash
curl -sLO "https://dl.k8s.io/release/$(curl -sL https://dl.k8s.io/release/stable-1.36.txt)/bin/linux/amd64/kubectl"
chmod +x kubectl && export PATH="$PWD:$PATH"
```

### 3 · Os repositórios no ECR e o login do Docker

Um repositório por serviço, com os nomes que o script usa. Se o script já
rodou nesta conta, o `create-repository` responde
`RepositoryAlreadyExistsException`, e é só seguir.

```bash
aws ecr create-repository --repository-name apm-lab-loja \
  --image-scanning-configuration scanOnPush=true
aws ecr create-repository --repository-name apm-lab-catalogo \
  --image-scanning-configuration scanOnPush=true
```

O Docker não entende credencial da AWS. A CLI troca essa credencial por uma
senha do registro, que vale 12 horas, e o `--password-stdin` evita que a senha
apareça na tela ou no histórico:

```bash
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRO"
# Login Succeeded
```

### 4 · Build, tag e push

São três operações, e na live vale mostrar uma de cada vez: o build cria a
imagem com um nome local, a tag dá a ela o endereço do ECR, e o push envia.

```bash
docker build --platform linux/amd64 -t "apm-lab-loja:$TAG" app/loja
docker build --platform linux/amd64 -t "apm-lab-catalogo:$TAG" app/catalogo

docker tag "apm-lab-loja:$TAG"     "$REGISTRO/apm-lab-loja:$TAG"
docker tag "apm-lab-catalogo:$TAG" "$REGISTRO/apm-lab-catalogo:$TAG"

docker push "$REGISTRO/apm-lab-loja:$TAG"
docker push "$REGISTRO/apm-lab-catalogo:$TAG"
```

O `--platform linux/amd64` casa a imagem com nó x86_64. Num Mac com chip Apple,
sem ele a imagem sai arm64 e o pod morre com `exec format error`. Se a coluna
`ARCH` do passo 2 mostrou `arm64`, use `linux/arm64`.

Para conferir que as duas chegaram:

```bash
aws ecr list-images --repository-name apm-lab-loja --filter tagStatus=TAGGED --output table
aws ecr list-images --repository-name apm-lab-catalogo --filter tagStatus=TAGGED --output table
```

### 5 · O namespace e a credencial da telemetria

O Secret mora dentro do namespace, então o namespace vem primeiro:

```bash
kubectl apply -f k8s/namespace.yaml
```

A credencial é opcional: sem ela a aplicação sobe igual e só a telemetria não
sai. Para ligar, escolha um caminho:

```bash
# declarativo: o k8s/secret.yaml preenchido a partir do modelo
# (não abra esse arquivo com a tela compartilhada)
kubectl apply -f k8s/secret.yaml

# imperativo: a chave é lida sem eco, para não aparecer na tela
printf 'chave de ingestão: '; read -rs NEW_RELIC_LICENSE_KEY; echo
kubectl -n apm-lab create secret generic telemetria \
  --from-literal=OTEL_EXPORTER_OTLP_ENDPOINT=https://otlp.nr-data.net \
  --from-literal=OTEL_EXPORTER_OTLP_HEADERS="api-key=$NEW_RELIC_LICENSE_KEY"
```

Conta na Europa usa `https://otlp.eu01.nr-data.net`. Para trocar a chave pelo
caminho imperativo, apague o Secret antes com
`kubectl -n apm-lab delete secret telemetria`. Criar o Secret antes dos
Deployments poupa um restart, porque o `envFrom` só é lido quando o contêiner
nasce. Se criar ou trocar depois, rode
`kubectl -n apm-lab rollout restart deploy/loja deploy/catalogo`.

### 6 · Só no Auto Mode: o balanceador público

Pelo console, a configuração rápida cria o cluster em EKS Auto Mode. Para saber
se é o seu caso:

```bash
kubectl get nodepools
```

Se a resposta for `the server doesn't have a resource type "nodepools"`, o
cluster não é Auto Mode: pule para o passo 7.

Se aparecerem `general-purpose` e `system`, é Auto Mode, e quem cria o
balanceador é o próprio EKS. Ele cria um NLB **interno** por padrão e só usa
subnet marcada com tag, então são duas mudanças antes de aplicar:

```bash
# 1 · marque as subnets públicas do cluster (na VPC default, todas são)
aws eks describe-cluster --name "$CLUSTER" \
  --query 'cluster.resourcesVpcConfig.subnetIds' --output text
aws ec2 create-tags --resources subnet-AAAA subnet-BBBB \
  --tags Key=kubernetes.io/role/elb,Value=1
```

```yaml
# 2 · em k8s/loja-service.yaml, a anotação que pede endereço público
metadata:
  name: loja
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
```

### 7 · O manifesto final, com o endereço das imagens

Os Deployments trazem `LOJA_IMAGEM` e `CATALOGO_IMAGEM` no campo `image`,
porque o endereço do ECR depende da conta. Aplicado sem troca, o pod fica em
`InvalidImageName`. Então o kustomize monta, o `sed` troca, e você confere
antes de aplicar:

```bash
kubectl kustomize k8s \
  | sed -e "s|LOJA_IMAGEM|$REGISTRO/apm-lab-loja:$TAG|" \
        -e "s|CATALOGO_IMAGEM|$REGISTRO/apm-lab-catalogo:$TAG|" \
  > /tmp/apm-lab.yaml

grep -n 'image:' /tmp/apm-lab.yaml                    # dois endereços do ECR, nenhum _IMAGEM
kubectl apply --dry-run=server -f /tmp/apm-lab.yaml   # o cluster valida sem criar nada
```

### 8 · Aplicar e esperar os pods

```bash
kubectl apply -f /tmp/apm-lab.yaml
kubectl -n apm-lab rollout status deploy/catalogo --timeout=240s
kubectl -n apm-lab rollout status deploy/loja --timeout=240s
kubectl -n apm-lab get pods -o wide
```

Os dois pods têm de chegar a `Running` com `READY 1/1`. No Auto Mode, a
primeira vez demora mais, porque o nó nasce junto.

### 9 · O endereço público

```bash
kubectl -n apm-lab get svc loja -w   # espere o EXTERNAL-IP sair de <pending>, depois Ctrl+C
HOST="$(kubectl -n apm-lab get svc loja -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')"
curl -s "http://$HOST/health"        # {"ok":true,"versao":"1.0.0"}
echo "http://$HOST"                  # abra no navegador
```

A AWS leva de 2 a 4 minutos para publicar o nome e aceitar tráfego.
`Could not resolve host` logo depois de o nome aparecer é o DNS do balanceador
propagando: espere e repita.

### Quando algo não sobe

| sintoma | causa provável | o que fazer |
|---|---|---|
| `kubectl` responde `Unauthorized` ou pede credencial | a sessão expirou, ou a identidade da CLI não é a que criou o cluster | renove a credencial; se persistir, crie a access entry abaixo |
| pod em `InvalidImageName` | o manifesto subiu sem a troca do passo 7 | refaça os passos 7 e 8 |
| pod em `ImagePullBackOff` | imagem ausente no ECR, ou nó sem permissão de leitura nele | `kubectl -n apm-lab describe pod` diz qual; a role do nó precisa de `AmazonEC2ContainerRegistryReadOnly` |
| `CrashLoopBackOff` com `exec format error` | imagem de outra arquitetura | confirme com `kubectl -n apm-lab logs deploy/loja --previous` e refaça o passo 4 com o `--platform` do nó |
| pod em `Pending` | não há nó, ou o nó é pequeno demais, como `t3.micro` | `kubectl -n apm-lab describe pod` mostra o motivo no fim |
| `EXTERNAL-IP` em `<pending>` por mais de 5 minutos | no Auto Mode, subnet sem a tag do passo 6 | os eventos no fim de `kubectl -n apm-lab describe svc loja` dizem o motivo |
| endereço existe, mas não responde de fora | no Auto Mode, o NLB nasceu interno | `kubectl -n apm-lab delete svc loja`, ponha a anotação do passo 6 e refaça os passos 7 e 8 |
| `docker push` com `denied` ou `no basic auth credentials` | o login do ECR venceu, ou foi feito em outra região | refaça o login do passo 3 |

A access entry dá acesso ao cluster a uma identidade que não o criou. O console
cria o cluster com a autenticação pela API do EKS ligada, que é o que estes
comandos exigem:

```bash
# o ARN da role (arn:aws:iam::CONTA:role/NOME), e não o assumed-role do get-caller-identity
PRINCIPAL="arn:aws:iam::$CONTA:role/NOME_DA_ROLE"
aws eks create-access-entry --cluster-name "$CLUSTER" --principal-arn "$PRINCIPAL"
aws eks associate-access-policy --cluster-name "$CLUSTER" --principal-arn "$PRINCIPAL" \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy \
  --access-scope type=cluster
```

### Quando o código muda

Com a mesma tag, refaça o passo 4 e reinicie. O `imagePullPolicy: Always` dos
Deployments faz o pod novo baixar a imagem outra vez:

```bash
kubectl -n apm-lab rollout restart deploy/loja deploy/catalogo
```

Com tag nova (`export TAG=1.0.1`), refaça os passos 4, 7 e 8. O rollout
acontece sozinho, porque a imagem mudou no manifesto, e `kubectl rollout undo`
volta para a imagem anterior. Com a mesma tag, o undo baixaria a imagem nova
de novo.

### Para desfazer

Na mesma ordem do `./cluster.sh down`, pelo mesmo motivo: o Service sai
primeiro, senão o balanceador fica órfão, cobrando.

```bash
kubectl -n apm-lab delete svc loja   # o balanceador vai junto
kubectl delete namespace apm-lab
# opcional: os repositórios, com as imagens dentro
aws ecr delete-repository --force --repository-name apm-lab-loja
aws ecr delete-repository --force --repository-name apm-lab-catalogo
```

O cluster nasceu na mão e sai na mão: node group primeiro, cluster depois. No
fim, confira se sobrou balanceador:

```bash
aws elb describe-load-balancers --query 'LoadBalancerDescriptions[].DNSName'   # Classic: cluster com node group
aws elbv2 describe-load-balancers --query 'LoadBalancers[].DNSName'           # NLB: cluster em Auto Mode
```

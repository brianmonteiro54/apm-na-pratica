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
